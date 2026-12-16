import 'dart:async' show Completer, Timer, unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show ContentType, Directory, File;

import 'package:crypto/crypto.dart' show md5;
import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/music/lx_host.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_platform_state.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// 已导入的 LX 音源一条（元数据进 Pref JSON，js 原文落文件）。
class LxSourceEntry {
  const LxSourceEntry({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.author = '',
    this.homepage = '',
    this.origin = 'local',
    this.originUrl = '',
    this.enabled = true,
    required this.addedAt,
    this.declared = const [],
    this.lastError = '',
  });

  /// js 内容 md5（同内容重复导入即覆盖更新）
  final String id;
  final String name;
  final String version;
  final String description;
  final String author;
  final String homepage;

  /// local 本地文件 / link 在线链接
  final String origin;
  final String originUrl;
  final bool enabled;
  final DateTime addedAt;

  /// inited 探活得到的平台能力（探活失败为空，请求时仍会尝试）
  final List<LxDeclaredSource> declared;

  /// 最近一次探活/请求错误（空=正常）
  final String lastError;

  String get platformSummary => declared.isEmpty
      ? '平台未探明'
      : declared.map((d) => LxPlatform.nameOf(d.key)).join(' / ');

  bool declares(String platform, String action) => declared.any(
      (d) => d.key == platform && d.supports(action));

  LxSourceEntry copyWith({
    bool? enabled,
    List<LxDeclaredSource>? declared,
    String? lastError,
  }) =>
      LxSourceEntry(
        id: id,
        name: name,
        version: version,
        description: description,
        author: author,
        homepage: homepage,
        origin: origin,
        originUrl: originUrl,
        enabled: enabled ?? this.enabled,
        addedAt: addedAt,
        declared: declared ?? this.declared,
        lastError: lastError ?? this.lastError,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'version': version,
        'description': description,
        'author': author,
        'homepage': homepage,
        'origin': origin,
        'originUrl': originUrl,
        'enabled': enabled,
        'addedAt': addedAt.millisecondsSinceEpoch,
        'declared': declared.map((d) => d.toJson()).toList(),
        'lastError': lastError,
      };

  static LxSourceEntry fromJson(Map<dynamic, dynamic> j) {
    String s(String k) => j[k]?.toString() ?? '';
    final rawDeclared = j['declared'];
    return LxSourceEntry(
      id: s('id'),
      name: s('name'),
      version: s('version'),
      description: s('description'),
      author: s('author'),
      homepage: s('homepage'),
      origin: s('origin').isEmpty ? 'local' : s('origin'),
      originUrl: s('originUrl'),
      enabled: j['enabled'] != false,
      addedAt: DateTime.fromMillisecondsSinceEpoch(
          (j['addedAt'] as num?)?.toInt() ?? 0),
      declared: rawDeclared is List
          ? rawDeclared
              .whereType<Map>()
              .map(LxDeclaredSource.fromJson)
              .toList()
          : const [],
      lastError: s('lastError'),
    );
  }
}

/// LX 音源管理（L3 音乐领域）：导入（本地 .js / 在线链接）、
/// 持久化、启停删除、按序解析 musicUrl/lyric/pic。
///
/// 持久化：元数据列表 JSON 存 Pref（lxMusicSources），js 原文存
/// appSupport/lx_sources/id.js——不新增 Hive 盒（storage.dart
/// 盒清单是启动期契约），文件+Pref 与 qjs 源缓存同思路。
/// 不内置任何音源：全部由用户自己导入。
class LxSourceService extends GetxService {
  /// 自注册兜底：main 未装配时首次取用即 put，页面可独立工作；
  /// 父级若在 main 显式注册则走注册实例。
  static LxSourceService get to => Get.isRegistered<LxSourceService>()
      ? Get.find<LxSourceService>()
      : Get.put(LxSourceService());

  final sources = RxList<LxSourceEntry>();
  final importing = false.obs;

  /// 当前使用音源 id（单选；解析/歌词先用它，失败自动试其他
  /// 已启用音源兜底）。'' = 未选，取首个启用源。
  final currentId = ''.obs;

  /// 当前使用音源（未选/已删/已停用时回落首个启用源；无则 null）
  LxSourceEntry? get current {
    for (final e in sources) {
      if (e.id == currentId.value && e.enabled) return e;
    }
    for (final e in sources) {
      if (e.enabled) return e;
    }
    return null;
  }

  bool isCurrent(LxSourceEntry entry) => current?.id == entry.id;

  /// 当前音源声明的平台 key 列表（下拉/搜索按它动态列平台）
  List<String> get currentDeclaredKeys =>
      [for (final d in current?.declared ?? const []) d.key];

  /// 当前音源声明的平台名（未知 key 如 sd 用音源自己报的名字）
  String declaredNameOf(String key) {
    // 已知平台用统一中文名，不裸显英文 key；未知 key 用音源声明名
    if (LxPlatform.names.containsKey(key)) {
      return LxPlatform.fullNameOf(key);
    }
    for (final d in current?.declared ?? const <LxDeclaredSource>[]) {
      if (d.key == key && d.name.isNotEmpty) {
        // 与已知平台同名（如 sd 与 qs 都叫汽水音乐）时加 key 区分
        final dup = currentDeclaredKeys.any((k) =>
            k != key && LxPlatform.fullNameOf(k) == d.name);
        return dup ? '${d.name}（$key）' : d.name;
      }
    }
    return key;
  }

  /// 切换当前音源：选中即启用并落盘，下一次解析起先用它；
  /// 平台下拉随新音源声明变，当前平台不支持时自动校正
  void setCurrent(LxSourceEntry entry) {
    if (!entry.enabled) {
      _replace(entry.copyWith(enabled: true), keepEnabled: false);
    }
    currentId.value = entry.id;
    Pref.lxCurrentSourceId = entry.id;
    sources.refresh();
    lxSyncPlatformWithDeclared(currentDeclaredKeys);
  }

  @override
  void onInit() {
    super.onInit();
    _load();
  }

  void _load() {
    final raw = Pref.lxMusicSources;
    final list = <LxSourceEntry>[];
    if (raw.isNotEmpty) {
      final parsed = JsonUtils.parse(raw);
      if (parsed is List) {
        list.addAll(
            parsed.whereType<Map>().map(LxSourceEntry.fromJson));
      }
    }
    sources
      ..clear()
      ..addAll(list)
      ..refresh();
    currentId.value = Pref.lxCurrentSourceId;
    lxSyncPlatformWithDeclared(currentDeclaredKeys);
  }

  void _persist() {
    Pref.lxMusicSources =
        JsonUtils.encode(sources.map((e) => e.toJson()).toList());
  }

  Directory get _dir => Directory(p.join(appSupportDirPath, 'lx_sources'));

  File _fileOf(String id) => File(p.join(_dir.path, '$id.js'));

  Future<String?> readScript(LxSourceEntry entry) async {
    final f = _fileOf(entry.id);
    if (!f.existsSync()) return null;
    return f.readAsString();
  }

  // ===== 导入 =====

  /// 本地文件导入（多选 .js）。返回 (成功数, 错误说明列表)。
  Future<(int, List<String>)> importLocalFiles() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['js', 'json'],
    );
    if (res.isEmpty) return (0, const <String>[]);
    var ok = 0;
    final errors = <String>[];
    importing.value = true;
    try {
      for (final f in res) {
        final path = f.path;
        if (path == null) continue;
        try {
          final script = await File(path).readAsString();
          await _importScript(script,
              origin: 'local', fallbackName: p.basenameWithoutExtension(path));
          ok++;
        } catch (e) {
          errors.add('${p.basename(path)}：$e');
        }
      }
    } finally {
      importing.value = false;
    }
    return (ok, errors);
  }

  /// 在线链接导入：下载 js 文本后同本地导入。链接本身不保存内容
  /// 订阅（不自动更新），originUrl 仅作来源记录。
  Future<LxSourceEntry> importFromLink(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const LxException('链接无效，请输入 http/https 开头的音源地址');
    }
    importing.value = true;
    try {
      final client = AppHttpClient.create();
      try {
        final req = await client.getUrl(uri);
        req.headers.set('user-agent',
            'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36');
        final resp = await req.close().timeout(const Duration(seconds: 20));
        if (resp.statusCode != 200) {
          throw LxException('下载失败（HTTP ${resp.statusCode}）');
        }
        final bytes = <int>[];
        await for (final chunk in resp) {
          bytes.addAll(chunk);
          if (bytes.length > 4 * 1024 * 1024) {
            throw const LxException('音源文件过大（超过 4MB）');
          }
        }
        final script = utf8.decode(bytes, allowMalformed: true);
        return await _importScript(script,
            origin: 'link',
            originUrl: url.trim(),
            fallbackName: p.basenameWithoutExtension(uri.path));
      } finally {
        client.close(force: true);
      }
    } finally {
      importing.value = false;
    }
  }

  Future<LxSourceEntry> _importScript(
    String script, {
    required String origin,
    String originUrl = '',
    required String fallbackName,
  }) async {
    final text = script.replaceFirst('\uFEFF', '');
    final jsonConfig = _parseJsonSourceConfig(text);
    if (jsonConfig == null &&
        (!text.contains('lx') ||
            !(text.contains('EVENT_NAMES') || text.contains('inited')))) {
      throw const LxException(
          '不是洛雪音源脚本（未找到 lx 协议标记，也不是 JSON 音源）');
    }
    final head = jsonConfig == null
        ? parseHeader(text)
        : <String, String>{
            'name': jsonConfig['name']?.toString() ?? '',
            'version': jsonConfig['version']?.toString() ?? '',
            'description': jsonConfig['description']?.toString() ?? '',
            'author': jsonConfig['author']?.toString() ?? '',
            'homepage': jsonConfig['homepage']?.toString() ?? '',
          };
    final id = md5.convert(utf8.encode(text)).toString();
    await _dir.create(recursive: true);
    await _fileOf(id).writeAsString(text, flush: true);
    var entry = LxSourceEntry(
      id: id,
      name: head['name']?.isNotEmpty == true ? head['name']! : fallbackName,
      version: head['version'] ?? '',
      description: head['description'] ?? '',
      author: head['author'] ?? '',
      homepage: head['homepage'] ?? '',
      origin: jsonConfig != null && origin == 'local' ? 'json' : origin,
      originUrl: originUrl,
      addedAt: DateTime.now(),
    );
    // JSON 音源声明直接来自配置；js 探活拿平台声明，
    // 失败不挡导入（网络/后端问题时先存后试）
    entry = jsonConfig != null
        ? entry.copyWith(declared: _declaredOfJsonConfig(jsonConfig))
        : await _probe(entry, text);
    // 更新替换旧版（审计：音源更新旧版保留优先——旧实现新版
    // 追加队尾、当前使用仍指旧版，解析永远先用旧的）：同
    // originUrl（链接更新）或同 id 的旧条目原位替换，启用态
    // 与当前使用一并转移，旧文件删除
    var idx = sources.indexWhere((e) => e.id == id);
    if (idx < 0 && originUrl.isNotEmpty) {
      idx = sources.indexWhere((e) => e.originUrl == originUrl);
    }
    if (idx >= 0) {
      final old = sources[idx];
      entry = entry.copyWith(enabled: old.enabled);
      sources[idx] = entry;
      if (currentId.value == old.id && old.id != id) {
        currentId.value = id;
        Pref.lxCurrentSourceId = id;
      }
      if (old.id != id) {
        try {
          final f = _fileOf(old.id);
          if (f.existsSync()) await f.delete();
        } catch (_) {}
      }
    } else {
      sources.add(entry);
    }
    sources.refresh();
    _persist();
    if (currentId.value.isEmpty) setCurrent(entry);
    lxSyncPlatformWithDeclared(currentDeclaredKeys);
    return entry;
  }

  /// JSON 格式音源配置解析。xu 的 JSON 音源样本未到
  /// （2026-12-14「样本以后发」），此处不臆造单一自创格式：
  /// 宽容认常见字段别名（api/apiUrl/baseUrl/server/url、
  /// qualitys/qualities、platforms 列表/逗号串/映射、
  /// sources 映射或 [{key,api}] 列表、data/config 包裹层），
  /// 但收紧误认——光有 url 的任意 JSON（书源/歌单等）不算
  /// 音源，须另有 platforms/sources/qualitys/type 标记或
  /// api 模板占位。api 为直链接口模板，可带 {source}/
  /// {songmid}/{quality}/{action} 占位，无占位拼查询参数；
  /// headers/method:post 随配置生效；接口回
  /// {url,headers,lyric,pic} JSON 或纯直链文本。
  /// 不是 JSON 音源返回 null（走 js 路径）。
  static String _jsonApiOf(Map<dynamic, dynamic> m, [String action = '']) {
    for (final k in [
      if (action.isNotEmpty) '${action}Api',
      if (action.isNotEmpty) '${action}Url',
      'api',
      'apiUrl',
      'baseUrl',
      'server',
      'url',
    ]) {
      final v = m[k]?.toString() ?? '';
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  static List<String> _jsonStrs(Object? v) {
    if (v is List) {
      return v.map((e) => e.toString()).where((e) => e.isNotEmpty).toList();
    }
    if (v is Map) return v.keys.map((e) => e.toString()).toList();
    if (v is String && v.isNotEmpty) {
      return v
          .split(RegExp(r'[,/、\s]+'))
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return const [];
  }

  static Map<String, dynamic>? _parseJsonSourceConfig(String text) {
    final trimmed = text.trim();
    if (!trimmed.startsWith('{')) return null;
    final parsedRaw = JsonUtils.parseMap(trimmed);
    if (parsedRaw == null) return null;
    var parsed = parsedRaw;
    // data/config 包裹层：内层像音源配置才下钻，名字等
    // 外层字段保留（内层优先）
    for (final wrap in const ['data', 'config']) {
      final inner = parsed[wrap];
      if (inner is Map &&
          (_jsonApiOf(inner).isNotEmpty || inner['sources'] != null)) {
        parsed = {...parsed, ...inner.cast<String, dynamic>()};
        break;
      }
    }
    // sources 列表形态归一成映射：[{key|source|platform, api…}]
    final rawSources = parsed['sources'];
    if (rawSources is List) {
      final map = <String, dynamic>{};
      for (final item in rawSources.whereType<Map>()) {
        final key = (item['key'] ?? item['source'] ?? item['platform'] ?? '')
            .toString();
        if (key.isNotEmpty) map[key] = item;
      }
      if (map.isNotEmpty) parsed['sources'] = map;
    }
    final api = _jsonApiOf(parsed);
    final sources = parsed['sources'];
    final hasSources = sources is Map && sources.isNotEmpty;
    if (api.isEmpty && !hasSources) return null;
    final typeMark =
        '${parsed['type'] ?? ''} ${parsed['kind'] ?? ''}'.toLowerCase();
    final marked = hasSources ||
        _jsonStrs(parsed['platforms']).isNotEmpty ||
        _jsonStrs(parsed['qualitys'] ?? parsed['qualities']).isNotEmpty ||
        typeMark.contains('music') ||
        typeMark.contains('lx') ||
        api.contains('{songmid}') ||
        api.contains('{source}') ||
        api.contains('{quality}') ||
        api.contains('{action}');
    if (!marked) return null;
    return parsed;
  }

  static List<LxDeclaredSource> _declaredOfJsonConfig(
      Map<String, dynamic> config) {
    final topQualitys =
        _jsonStrs(config['qualitys'] ?? config['qualities']);
    final sources = config['sources'];
    if (sources is Map && sources.isNotEmpty) {
      return [
        for (final e in sources.entries)
          LxDeclaredSource(
            key: e.key.toString(),
            name: e.value is Map
                ? (e.value as Map)['name']?.toString() ??
                    LxPlatform.nameOf(e.key.toString())
                : LxPlatform.nameOf(e.key.toString()),
            actions: e.value is Map &&
                    _jsonStrs((e.value as Map)['actions']).isNotEmpty
                ? _jsonStrs((e.value as Map)['actions'])
                : const ['musicUrl', 'lyric', 'pic'],
            qualitys: e.value is Map &&
                    _jsonStrs((e.value as Map)['qualitys'] ??
                            (e.value as Map)['qualities'])
                        .isNotEmpty
                ? _jsonStrs((e.value as Map)['qualitys'] ??
                    (e.value as Map)['qualities'])
                : topQualitys,
          ),
      ];
    }
    final platforms = _jsonStrs(config['platforms']);
    return [
      for (final key
          in platforms.isEmpty ? const ['kw', 'tx', 'wy', 'kg'] : platforms)
        LxDeclaredSource(
          key: key,
          name: LxPlatform.nameOf(key),
          actions: const ['musicUrl', 'lyric', 'pic'],
          qualitys: topQualitys,
        ),
    ];
  }

  /// JSON 音源请求：按平台取 api 模板，填占位/拼参后请求；
  /// 配置 headers 原样带上，method:post 时 JSON 体发
  /// {source,action,songmid,quality,musicInfo}。
  /// 取消信号/超时直接掐连接，不占竞速位。
  Future<Object?> _requestJsonSource(
    Map<String, dynamic> config, {
    required String source,
    required String action,
    required Map<String, Object?> musicInfo,
    String? quality,
    Future<void>? cancelSignal,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    var template = '';
    Map<dynamic, dynamic>? per;
    final sources = config['sources'];
    if (sources is Map && sources[source] is Map) {
      per = sources[source] as Map;
      template = _jsonApiOf(per, action);
    }
    if (template.isEmpty) template = _jsonApiOf(config, action);
    if (template.isEmpty) throw const LxException('JSON 音源未配置接口地址');
    final songmid = musicInfo['songmid']?.toString() ?? '';
    var url = template
        .replaceAll('{source}', Uri.encodeComponent(source))
        .replaceAll('{songmid}', Uri.encodeComponent(songmid))
        .replaceAll('{id}', Uri.encodeComponent(songmid))
        .replaceAll('{quality}', Uri.encodeComponent(quality ?? ''))
        .replaceAll('{action}', Uri.encodeComponent(action));
    final method =
        (per?['method'] ?? config['method'] ?? 'get').toString().toLowerCase();
    if (method != 'post' && !template.contains('{')) {
      final sep = url.contains('?') ? '&' : '?';
      url = '$url${sep}source=${Uri.encodeComponent(source)}'
          '&songmid=${Uri.encodeComponent(songmid)}'
          '&quality=${Uri.encodeComponent(quality ?? '')}'
          '&action=${Uri.encodeComponent(action)}';
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const LxException('JSON 音源接口地址无效');
    }
    final client = AppHttpClient.create();
    final killer = Timer(timeout, () => client.close(force: true));
    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) => client.close(force: true)));
    }
    try {
      final req =
          method == 'post' ? await client.postUrl(uri) : await client.getUrl(uri);
      req.headers.set('user-agent',
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36');
      for (final headers in [config['headers'], per?['headers']]) {
        if (headers is Map) {
          headers.forEach((k, v) => req.headers.set('$k', '$v'));
        }
      }
      if (method == 'post') {
        req.headers.contentType = ContentType.json;
        req.write(JsonUtils.encode({
          'source': source,
          'action': action,
          'songmid': songmid,
          'quality': quality ?? '',
          'musicInfo': musicInfo,
        }));
      }
      final resp = await req.close();
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
        if (bytes.length > 2 * 1024 * 1024) break;
      }
      if (resp.statusCode != 200) {
        throw LxException('JSON 音源请求失败（HTTP ${resp.statusCode}）');
      }
      final body = utf8.decode(bytes, allowMalformed: true).trim();
      final json = JsonUtils.parseMap(body);
      if (json != null) {
        final data = json['data'];
        return data is Map && (data['url'] != null || data['lyric'] != null)
            ? data
            : json;
      }
      return body;
    } finally {
      killer.cancel();
      client.close(force: true);
    }
  }

  /// 头注释解析：/*! @name ... @version ... */（样本统一形态，
  /// 键大小写不敏感，值取整行 trim）。
  static Map<String, String> parseHeader(String script) {
    final head = script.length > 4096 ? script.substring(0, 4096) : script;
    final out = <String, String>{};
    final re = RegExp(r'@(\w+)\s+([^\r\n*]+)');
    for (final m in re.allMatches(head)) {
      final key = m.group(1)!.toLowerCase();
      final value = m.group(2)!.trim();
      if (value.isNotEmpty && !out.containsKey(key)) out[key] = value;
    }
    return out;
  }

  Future<LxSourceEntry> _probe(LxSourceEntry entry, String script) async {
    try {
      final outcome = await LxHost.probe(
        script: script,
        scriptInfo: _scriptInfo(entry, script),
      );
      return entry.copyWith(declared: outcome.declared, lastError: '');
    } catch (e) {
      return entry.copyWith(lastError: '$e');
    }
  }

  /// 重新探活（刷新平台声明/清除错误态）。
  Future<void> refreshDeclared(LxSourceEntry entry) async {
    final script = await readScript(entry);
    if (script == null) {
      _replace(entry.copyWith(lastError: '音源文件丢失，请重新导入'));
      return;
    }
    _replace(await _probe(entry, script));
  }

  /// 回写条目。默认保留现行启用态：解析/探活是异步的，
  /// 期间用户停用该源，成功回写拿旧快照覆盖会把它重新
  /// 启用（审计中等项）；只有显式启停/设当前才改启用态。
  void _replace(LxSourceEntry entry, {bool keepEnabled = true}) {
    final idx = sources.indexWhere((e) => e.id == entry.id);
    if (idx < 0) return;
    sources[idx] =
        keepEnabled ? entry.copyWith(enabled: sources[idx].enabled) : entry;
    sources.refresh();
    _persist();
  }

  Future<void> setEnabled(LxSourceEntry entry, bool enabled) async {
    _replace(entry.copyWith(enabled: enabled), keepEnabled: false);
    // 当前源被停用：当前使用顺延到下一个启用源，不留假当前
    if (!enabled && currentId.value == entry.id) {
      final next = current;
      currentId.value = next?.id ?? '';
      Pref.lxCurrentSourceId = currentId.value;
      sources.refresh();
    }
  }

  Future<void> remove(LxSourceEntry entry) async {
    sources.removeWhere((e) => e.id == entry.id);
    if (currentId.value == entry.id) {
      final next = current;
      currentId.value = next?.id ?? '';
      Pref.lxCurrentSourceId = currentId.value;
    }
    sources.refresh();
    _persist();
    try {
      final f = _fileOf(entry.id);
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  }

  Map<String, Object?> _scriptInfo(LxSourceEntry entry, String script) => {
        'name': entry.name,
        'version': entry.version,
        'description': entry.description,
        'author': entry.author,
        'homepage': entry.homepage,
        'rawScript': script,
      };

  // ===== 解析调度 =====

  /// 候选源：启用且（声明支持该平台+动作，或声明为空待试）。
  /// 声明明确不支持的跳过，避免无谓 eval。
  List<LxSourceEntry> _candidates(String platform, String action) {
    final list = sources.where((e) {
      if (!e.enabled) return false;
      if (e.declared.isEmpty) return true;
      return e.declares(platform, action);
    }).toList();
    // 当前使用音源排最前先解析；失败再逐个试其他已启用源兜底
    final cur = current;
    if (cur != null) {
      list.sort((a, b) =>
          (a.id == cur.id ? 0 : 1).compareTo(b.id == cur.id ? 0 : 1));
    }
    return list;
  }

  bool get hasEnabled => sources.any((e) => e.enabled);

  /// 当前音源声明的全部音质档（菜单与声明对齐，审计小项：
  /// 旧菜单写死 128k/320k/flac，声明 flac24bit 的源选不到）；
  /// 无声明回落三档
  List<String> get declaredQualitys {
    final found = <String>{
      for (final d in current?.declared ?? const <LxDeclaredSource>[])
        ...d.qualitys,
    };
    if (found.isEmpty) return const ['128k', '320k', 'flac'];
    return found.toList()
      ..sort((a, b) {
        int rank(String q) {
          final i = lxQualityOrder.indexOf(q);
          return i < 0 ? lxQualityOrder.length : i;
        }

        return rank(a).compareTo(rank(b));
      });
  }

  /// 候选竞速：当前源先跑 5 秒抢先窗，未出结果其余候选
  /// 并行加入（同时在途上限 4，余下排队等位），先成功先用；
  /// 整体 25 秒封顶。赢家出线/整体超时即发取消信号：在途
  /// 隔离 worker 被中断销毁、排队候选永不启动——旧实现
  /// 25s 废弃任务仍在单 worker 队列逐个跑满，后续解析
  /// 排队数分钟（审计严重项）。单候选给足 24s，多候选
  /// 单次 15s（抢先窗 5s + 15s 仍在整体封顶内）。
  /// [cancelSignal] 外部取消（歌词竞速已出赢家等）同效。
  Future<T?> _raceCandidates<T>(
    List<LxSourceEntry> candidates,
    Future<T?> Function(
      LxSourceEntry entry,
      Future<void> cancelSignal,
      Duration attemptTimeout,
    ) tryOne,
    List<String> errors, {
    Future<void>? cancelSignal,
  }) async {
    if (candidates.isEmpty) return null;
    final completer = Completer<T?>();
    final cancel = Completer<void>();
    void fireCancel() {
      if (!cancel.isCompleted) cancel.complete();
    }

    if (cancelSignal != null) {
      unawaited(cancelSignal.then((_) {
        fireCancel();
        if (!completer.isCompleted) completer.complete(null);
      }));
    }
    final attemptTimeout = candidates.length == 1
        ? const Duration(seconds: 24)
        : const Duration(seconds: 15);
    var next = 0;
    var running = 0;
    var headOpen = candidates.length == 1;
    Timer? headTimer;
    late final void Function() pump;

    void finish(T? result) {
      if (completer.isCompleted) return;
      completer.complete(result);
      fireCancel();
    }

    void startOne(LxSourceEntry entry) {
      running++;
      unawaited(() async {
        try {
          final result =
              await tryOne(entry, cancel.future, attemptTimeout);
          if (result != null) {
            finish(result);
            return;
          }
          if (!completer.isCompleted) {
            errors.add('${entry.name}：未返回结果');
          }
        } catch (e) {
          if (!completer.isCompleted) {
            errors.add('${entry.name}：$e');
          }
        } finally {
          running--;
          // 首源抢先窗内快速失败：立刻放开其余候选补位
          if (!headOpen && next < candidates.length) {
            headOpen = true;
            headTimer?.cancel();
          }
          if (!completer.isCompleted) {
            if (next >= candidates.length && running == 0) {
              finish(null);
            } else {
              pump();
            }
          }
        }
      }());
    }

    pump = () {
      while (!completer.isCompleted &&
          running < 4 &&
          next < candidates.length &&
          (headOpen || next == 0)) {
        startOne(candidates[next++]);
      }
    };

    pump();
    if (candidates.length > 1) {
      headTimer = Timer(const Duration(seconds: 5), () {
        headOpen = true;
        pump();
      });
    }
    final result = await completer.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () {
        errors.add('解析超时（25s）');
        fireCancel();
        return null;
      },
    );
    headTimer?.cancel();
    fireCancel();
    return result;
  }

  /// 单源执行：JSON 音源走接口模板，js 音源走 LX 宿主。
  /// 返回 (result, declared)；declared 仅 js 探活产物有。
  Future<(Object?, List<LxDeclaredSource>)> _requestEntry(
    LxSourceEntry entry, {
    required String source,
    required String action,
    required Map<String, Object?> musicInfo,
    String? quality,
    Map<String, Object?> extraInfo = const {},
    Future<void>? cancelSignal,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final script = await readScript(entry);
    if (script == null) throw const LxException('音源文件丢失');
    final jsonConfig = _parseJsonSourceConfig(script);
    if (jsonConfig != null) {
      final result = await _requestJsonSource(
        jsonConfig,
        source: source,
        action: action,
        musicInfo: {...musicInfo, ...extraInfo},
        quality: quality,
        cancelSignal: cancelSignal,
        timeout: timeout,
      );
      return (result, const <LxDeclaredSource>[]);
    }
    final outcome = await LxHost.request(
      script: script,
      scriptInfo: _scriptInfo(entry, script),
      source: source,
      action: action,
      musicInfo: musicInfo,
      quality: quality,
      extraInfo: extraInfo,
      timeout: timeout,
      cancelSignal: cancelSignal,
    );
    return (outcome.result, outcome.declared);
  }

  /// 解析播放直链：本地平台直读本地文件（不走音源，审计：
  /// 本地平台歌曲无法播放无本地直读）；其余候选竞速先中先用。
  /// 全部失败抛 [LxException]（带各源错误摘要）。
  Future<LxMusicUrlResult> resolveMusicUrl(
      LxMusicInfo info, String quality,
      {Future<void>? cancelSignal}) async {
    if (info.source == LxPlatform.local) {
      final rawPath = (info.raw['path'] ?? info.raw['url'] ?? info.songmid)
          .toString();
      if (rawPath.isEmpty) throw const LxException('本地歌曲路径为空');
      final url = rawPath.startsWith('file://') ||
              rawPath.startsWith('http')
          ? rawPath
          : Uri.file(rawPath).toString();
      final path =
          url.startsWith('file://') ? Uri.parse(url).toFilePath() : rawPath;
      if (!File(path).existsSync()) {
        throw const LxException('本地文件不存在，可能已被移动或删除');
      }
      return LxMusicUrlResult(url: url);
    }
    final candidates = _candidates(info.source, 'musicUrl');
    if (candidates.isEmpty) {
      throw LxException(sources.isEmpty
          ? '还没有导入音源，请先到「音源管理」导入洛雪音源'
          : '没有支持${LxPlatform.nameOf(info.source)}的已启用音源');
    }
    final errors = <String>[];
    final result = await _raceCandidates<LxMusicUrlResult>(
      candidates,
      (entry, signal, attemptTimeout) async {
        final (raw, declared) = await _requestEntry(
          entry,
          source: info.source,
          action: 'musicUrl',
          musicInfo: info.toMusicInfoJson(),
          quality: quality,
          cancelSignal: signal,
          timeout: attemptTimeout,
        );
        final parsed = _parseMusicUrlResult(raw);
        if (parsed != null &&
            (entry.lastError.isNotEmpty ||
                entry.declared.isEmpty && declared.isNotEmpty)) {
          _replace(entry.copyWith(
              declared: declared.isEmpty ? entry.declared : declared,
              lastError: ''));
        }
        return parsed;
      },
      errors,
      cancelSignal: cancelSignal,
    );
    if (result != null) return result;
    throw LxException('解析失败\n${errors.join('\n')}');
  }

  LxMusicUrlResult? _parseMusicUrlResult(Object? raw) {
    if (raw is String && raw.startsWith('http')) {
      return LxMusicUrlResult(url: raw);
    }
    if (raw is Map) {
      final url = raw['url']?.toString() ?? '';
      if (url.startsWith('http')) {
        // 防盗链请求头随产物带出（审计：headers 丢 403）
        final rawHeaders = raw['headers'];
        return LxMusicUrlResult(
          url: url,
          lyric: raw['lyric']?.toString(),
          pic: (raw['cover'] ?? raw['pic'])?.toString(),
          headers: rawHeaders is Map
              ? {
                  for (final e in rawHeaders.entries)
                    e.key.toString(): e.value.toString(),
                }
              : const {},
        );
      }
    }
    return null;
  }

  /// 搜索走音源 handler 的 search 动作（聚合源扩展协议，
  /// 样本 qs/jo/bl/mg 等声明了 search）：info 带 key/keyword/
  /// limit/page 多种叫法，返回列表形态各源不一，宽容解析。
  /// 无源支持/全失败返回空列表，由调用方走公开端点兜底。
  Future<List<LxMusicInfo>> searchViaSource(
      String platform, String keyword, int page,
      {Future<void>? cancelSignal}) async {
    final errors = <String>[];
    final result = await _raceCandidates<List<LxMusicInfo>>(
      _candidates(platform, 'search'),
      (entry, signal, attemptTimeout) async {
        final (raw, _) = await _requestEntry(
          entry,
          source: platform,
          action: 'search',
          musicInfo: const {},
          extraInfo: {
            'key': keyword,
            'keyword': keyword,
            'limit': 30,
            'page': page,
          },
          cancelSignal: signal,
          timeout: attemptTimeout,
        );
        final list = _parseSearchResult(platform, raw);
        return list.isEmpty ? null : list;
      },
      errors,
      cancelSignal: cancelSignal,
    );
    return result ?? const [];
  }

  List<LxMusicInfo> _parseSearchResult(String platform, Object? raw) {
    Object? list = raw;
    if (raw is Map) {
      list = raw['list'] ?? raw['data'] ?? raw['songs'] ?? raw['result'];
      if (list is Map) list = list['list'] ?? list['songs'];
    }
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final mid = (item['songmid'] ??
              item['id'] ??
              item['hash'] ??
              item['mid'] ??
              item['copyrightId'] ??
              '')
          .toString();
      final name = (item['name'] ?? item['title'] ?? item['songname'] ?? '')
          .toString();
      if (mid.isEmpty || name.isEmpty) continue;
      final singerRaw = item['singer'] ?? item['artist'] ?? item['author'];
      final singer = singerRaw is List
          ? singerRaw
              .map((e) => e is Map ? (e['name'] ?? '').toString() : '$e')
              .where((e) => e.isNotEmpty)
              .join('、')
          : (singerRaw ?? '').toString();
      final albumRaw = item['albumName'] ?? item['album'];
      final dur = item['durationSec'] is num
          ? (item['durationSec'] as num).toInt()
          : int.tryParse('${item['duration'] ?? ''}') ?? 0;
      out.add(LxMusicInfo(
        source: platform,
        songmid: mid,
        name: name,
        singer: singer,
        albumName: albumRaw is Map
            ? (albumRaw['name'] ?? '').toString()
            : (albumRaw ?? '').toString(),
        interval: (item['interval'] ?? '').toString(),
        durationSec: dur,
        img: (item['img'] ?? item['pic'] ?? item['cover'] ?? '').toString(),
        qualitys: const [],
        raw: {
          for (final e in item.entries)
            if (e.value is String || e.value is num || e.value is bool)
              e.key.toString(): e.value,
          'hash': mid,
        },
      ));
    }
    return out;
  }

  /// 歌词：候选竞速先中先用；本地轨读同名 .lrc；
  /// 全失败返回 null（不挡播放）。
  Future<LxLyric?> fetchLyric(LxMusicInfo info,
      {Future<void>? cancelSignal}) async {
    if (info.source == LxPlatform.local) {
      final rawPath = (info.raw['path'] ?? info.raw['url'] ?? info.songmid)
          .toString();
      final path = rawPath.startsWith('file://')
          ? Uri.parse(rawPath).toFilePath()
          : rawPath;
      final dot = path.lastIndexOf('.');
      if (dot > 0) {
        try {
          final f = File('${path.substring(0, dot)}.lrc');
          if (f.existsSync()) {
            final text = await f.readAsString();
            if (text.trim().isNotEmpty) return LxLyric(lyric: text);
          }
        } catch (_) {}
      }
      return null;
    }
    final errors = <String>[];
    return _raceCandidates<LxLyric>(
      _candidates(info.source, 'lyric'),
      (entry, signal, attemptTimeout) async {
        final (raw, _) = await _requestEntry(
          entry,
          source: info.source,
          action: 'lyric',
          musicInfo: info.toMusicInfoJson(),
          cancelSignal: signal,
          timeout: attemptTimeout,
        );
        final lyric = _parseLyric(raw);
        return (lyric == null || lyric.isEmpty) ? null : lyric;
      },
      errors,
      cancelSignal: cancelSignal,
    );
  }

  LxLyric? _parseLyric(Object? raw) {
    if (raw is String && raw.trim().isNotEmpty) {
      return LxLyric(lyric: raw);
    }
    if (raw is Map) {
      final lyric = raw['lyric']?.toString() ?? '';
      if (lyric.trim().isEmpty) return null;
      return LxLyric(
        lyric: lyric,
        tlyric: raw['tlyric']?.toString(),
        rlyric: raw['rlyric']?.toString(),
        lxlyric: raw['lxlyric']?.toString(),
      );
    }
    return null;
  }

  /// 封面：pic action 兜底（搜索结果无图时）；失败返回 null。
  Future<String?> fetchPic(LxMusicInfo info) {
    final errors = <String>[];
    return _raceCandidates<String>(
      _candidates(info.source, 'pic'),
      (entry, signal, attemptTimeout) async {
        final (raw, _) = await _requestEntry(
          entry,
          source: info.source,
          action: 'pic',
          musicInfo: info.toMusicInfoJson(),
          cancelSignal: signal,
          timeout: attemptTimeout,
        );
        final url = raw is Map
            ? (raw['url'] ?? raw['pic'] ?? raw['cover'] ?? '').toString()
            : raw?.toString() ?? '';
        return url.startsWith('http') ? url : null;
      },
      errors,
    );
  }
}
