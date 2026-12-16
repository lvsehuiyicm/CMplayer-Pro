import 'dart:convert' show utf8;
import 'dart:io' show Directory, File;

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
    if (!entry.enabled) _replace(entry.copyWith(enabled: true));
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
      allowedExtensions: ['js'],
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
    if (!text.contains('lx') ||
        !(text.contains('EVENT_NAMES') || text.contains('inited'))) {
      throw const LxException('不是洛雪音源脚本（未找到 lx 协议标记）');
    }
    final head = parseHeader(text);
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
      origin: origin,
      originUrl: originUrl,
      addedAt: DateTime.now(),
    );
    // 探活拿平台声明；失败不挡导入（网络/后端问题时先存后试）
    entry = await _probe(entry, text);
    final idx = sources.indexWhere((e) => e.id == id);
    if (idx >= 0) {
      sources[idx] = entry.copyWith(enabled: sources[idx].enabled);
    } else {
      sources.add(entry);
    }
    sources.refresh();
    _persist();
    if (currentId.value.isEmpty) setCurrent(entry);
    return entry;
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

  void _replace(LxSourceEntry entry) {
    final idx = sources.indexWhere((e) => e.id == entry.id);
    if (idx < 0) return;
    sources[idx] = entry;
    sources.refresh();
    _persist();
  }

  Future<void> setEnabled(LxSourceEntry entry, bool enabled) async {
    _replace(entry.copyWith(enabled: enabled));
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

  /// 按列表顺序逐个音源解析播放直链，先成功先用。
  /// 全部失败抛 [LxException]（带各源错误摘要）。
  Future<LxMusicUrlResult> resolveMusicUrl(
      LxMusicInfo info, String quality) async {
    final candidates = _candidates(info.source, 'musicUrl');
    if (candidates.isEmpty) {
      throw LxException(sources.isEmpty
          ? '还没有导入音源，请先到「音源管理」导入洛雪音源'
          : '没有支持${LxPlatform.nameOf(info.source)}的已启用音源');
    }
    final errors = <String>[];
    for (final entry in candidates) {
      try {
        final script = await readScript(entry);
        if (script == null) throw const LxException('音源文件丢失');
        final outcome = await LxHost.request(
          script: script,
          scriptInfo: _scriptInfo(entry, script),
          source: info.source,
          action: 'musicUrl',
          musicInfo: info.toMusicInfoJson(),
          quality: quality,
        );
        final result = _parseMusicUrlResult(outcome.result);
        if (result != null) {
          if (entry.lastError.isNotEmpty ||
              entry.declared.isEmpty && outcome.declared.isNotEmpty) {
            _replace(entry.copyWith(
                declared: outcome.declared.isEmpty
                    ? entry.declared
                    : outcome.declared,
                lastError: ''));
          }
          return result;
        }
        errors.add('${entry.name}：未返回播放地址');
      } catch (e) {
        errors.add('${entry.name}：$e');
      }
    }
    throw LxException('解析失败\n${errors.join('\n')}');
  }

  LxMusicUrlResult? _parseMusicUrlResult(Object? raw) {
    if (raw is String && raw.startsWith('http')) {
      return LxMusicUrlResult(url: raw);
    }
    if (raw is Map) {
      final url = raw['url']?.toString() ?? '';
      if (url.startsWith('http')) {
        return LxMusicUrlResult(
          url: url,
          lyric: raw['lyric']?.toString(),
          pic: (raw['cover'] ?? raw['pic'])?.toString(),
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
      String platform, String keyword, int page) async {
    for (final entry in _candidates(platform, 'search')) {
      try {
        final script = await readScript(entry);
        if (script == null) continue;
        final outcome = await LxHost.request(
          script: script,
          scriptInfo: _scriptInfo(entry, script),
          source: platform,
          action: 'search',
          musicInfo: const {},
          extraInfo: {
            'key': keyword,
            'keyword': keyword,
            'limit': 30,
            'page': page,
          },
        );
        final list = _parseSearchResult(platform, outcome.result);
        if (list.isNotEmpty) return list;
      } catch (_) {}
    }
    return const [];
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
        qualitys: const ['128k', '320k', 'flac'],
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

  /// 歌词：逐个支持 lyric 的音源尝试；全失败返回 null（不挡播放）。
  Future<LxLyric?> fetchLyric(LxMusicInfo info) async {
    for (final entry in _candidates(info.source, 'lyric')) {
      try {
        final script = await readScript(entry);
        if (script == null) continue;
        final outcome = await LxHost.request(
          script: script,
          scriptInfo: _scriptInfo(entry, script),
          source: info.source,
          action: 'lyric',
          musicInfo: info.toMusicInfoJson(),
        );
        final lyric = _parseLyric(outcome.result);
        if (lyric != null && !lyric.isEmpty) return lyric;
      } catch (_) {}
    }
    return null;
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
  Future<String?> fetchPic(LxMusicInfo info) async {
    for (final entry in _candidates(info.source, 'pic')) {
      try {
        final script = await readScript(entry);
        if (script == null) continue;
        final outcome = await LxHost.request(
          script: script,
          scriptInfo: _scriptInfo(entry, script),
          source: info.source,
          action: 'pic',
          musicInfo: info.toMusicInfoJson(),
        );
        final url = outcome.result?.toString() ?? '';
        if (url.startsWith('http')) return url;
      } catch (_) {}
    }
    return null;
  }
}
