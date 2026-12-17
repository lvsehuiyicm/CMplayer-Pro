import 'package:ds_player/services/book/legado_media.dart'
    show normalizeDownloadUrls;

/// 「阅读」(legado) 书源模型：用户自己导入的书源包解析产物。
/// 原始 JSON 整份保留在 [LegadoSource.raw]，规则字段按需取，
/// 导入/导出不丢源作者的任何字段。
class LegadoSource {
  LegadoSource(this.raw);

  final Map<String, dynamic> raw;

  String get name => _s('bookSourceName');
  String get url => _s('bookSourceUrl');
  String get group => _s('bookSourceGroup');
  /// 书源类型：0 小说 / 1 音频 / 2 漫画 / 3 文件 / 4 视频。
  /// 原始值可能是字符串数字，统一容错转 int，未知值按小说处理。
  int get type {
    final v = raw['bookSourceType'];
    final n = v is num ? v.toInt() : int.tryParse(v?.toString() ?? '');
    return (n != null && n >= 0 && n <= 4) ? n : 0;
  }

  bool get isNovel => type == 0;
  bool get isAudio => type == 1;
  bool get isComic => type == 2;
  bool get isFile => type == 3;
  bool get isVideo => type == 4;

  /// 类型中文名（徽标/校验文案用）。
  String get typeLabel => switch (type) {
        1 => '音频',
        2 => '漫画',
        3 => '文件',
        4 => '视频',
        _ => '小说',
      };

  /// 入书架时写进 NovelShelfItem.sourceKind 的形态键。
  String get sourceKindKey => switch (type) {
        1 => 'audio',
        2 => 'comic',
        3 => 'file',
        4 => 'video',
        _ => 'novel',
      };
  int get weight => (raw['weight'] as num?)?.toInt() ?? 0;
  int get customOrder => (raw['customOrder'] as num?)?.toInt() ?? 0;
  bool get enabled => raw['enabled'] != false;
  set enabled(bool v) => raw['enabled'] = v;

  /// 所属书源包（0.0.52，xu：导入哪个包点哪个包看，
  /// 不混在一起）：包信息随源原始 JSON 落盘/备份，
  /// 旧源/旧备份没有这两个字段 = 未分组，不丢。
  String get packId => _s('_cmPackId');
  set packId(String v) => raw['_cmPackId'] = v;
  String get packName {
    final n = _s('_cmPackName').trim();
    // 导入时名字是什么就显示什么（xu 2026-12-17 纠正：
    // 不许自动去掉 bookSource_ 前头），已有包同样原样。
    return n.isEmpty ? legadoUngroupedPackName : n;
  }

  set packName(String v) => raw['_cmPackName'] = v;

  /// 整包开关（与单个源启停分开记：关包再开包，
  /// 包内单个源原来的启停选择还在）
  bool get packEnabled => raw['_cmPackEnabled'] != false;
  set packEnabled(bool v) => raw['_cmPackEnabled'] = v;

  /// 真正能用的源：整包开着且单个源开着。搜书/发现/
  /// 换源/补封面一律按这个口径，不混停用包的源。
  bool get effectiveEnabled => packEnabled && enabled;
  bool get enabledExplore => raw['enabledExplore'] != false;
  bool get cookieJar => raw['enabledCookieJar'] == true;
  String get searchUrl => _s('searchUrl');
  String get exploreUrl => _s('exploreUrl');
  String get header => _s('header');
  String get loginUrl => _s('loginUrl');
  String get loginUi => _s('loginUi');
  String get loginCheckJs => _s('loginCheckJs');

  /// 要登录的源（有登录地址或登录表单）
  bool get hasLogin => loginUrl.isNotEmpty || loginUi.isNotEmpty;
  String get bookUrlPattern => _s('bookUrlPattern');

  /// 校验关键词（ruleSearch.checkKeyWord，336 源）：源作者给的
  /// 精确书名，书源校验时优先拿它搜（精确命中常直达详情页）。
  String get checkKeyWord => _rule('ruleSearch', 'checkKeyWord');
  String get jsLib => _s('jsLib');
  String get concurrentRate => _s('concurrentRate');

  /// 唯一键：包 + 源地址。同一个源在不同包里是两份，
  /// 启停/登录态/变量/cookie 互不串（身份含包）；
  /// 未分组旧源键仍是纯地址，旧登录态不丢。
  String get key => packId.isEmpty ? url : '$packId\n$url';

  bool get searchable => searchUrl.isNotEmpty && _rule('ruleSearch', 'bookList').isNotEmpty;
  bool get explorable =>
      enabledExplore && exploreUrl.isNotEmpty && _rule('ruleExplore', 'bookList').isNotEmpty;

  String _s(String k) => raw[k]?.toString() ?? '';

  Map<String, dynamic> ruleMap(String section) {
    final v = raw[section];
    return v is Map ? Map<String, dynamic>.from(v) : const {};
  }

  String rule(String section, String field) => _rule(section, field);

  String _rule(String section, String field) {
    final v = ruleMap(section)[field];
    return v?.toString() ?? '';
  }
}


/// 未分组包名：0.0.52 以前导入混在一起的旧源归这里。
const String legadoUngroupedPackName = '以前导入的（未分组）';

/// 包名归一：去首尾空白；空名回落未分组。
String legadoNormalizePackName(String name) {
  final n = name.trim();
  return n.isEmpty ? legadoUngroupedPackName : n;
}

/// 包身份由包名定：重复导入同名包是更新同一包，
/// 不重复堆一份。未分组包 id 为空（旧源键不变）。
String legadoPackIdForName(String name) {
  final n = legadoNormalizePackName(name);
  return n == legadoUngroupedPackName ? '' : 'pack:$n';
}

/// 本地文件名 → 包名：只去目录去扩展名，名字原样保留
/// （bookSource_全部合并待校验版.json → bookSource_全部合并待校验版）。
String legadoPackNameFromFileName(String fileName) {
  var n = fileName.replaceAll('\\', '/').split('/').last.trim();
  final dot = n.lastIndexOf('.');
  if (dot > 0) n = n.substring(0, dot);
  return legadoNormalizePackName(n);
}

/// 在线链接 → 包名：取路径最后一段去扩展名并解码，
/// 没有文件名就用域名（链接名）。
String legadoPackNameFromLink(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return legadoUngroupedPackName;
  final segs = uri.pathSegments.where((e) => e.trim().isNotEmpty).toList();
  if (segs.isNotEmpty) {
    var last = segs.last;
    try {
      last = Uri.decodeComponent(last);
    } catch (_) {}
    final name = legadoPackNameFromFileName(last);
    if (name != legadoUngroupedPackName) return name;
  }
  return legadoNormalizePackName(uri.host);
}

/// 一个书源包的汇总（管理页/发现页包列表共用）。
class LegadoSourcePack {
  const LegadoSourcePack({
    required this.id,
    required this.name,
    required this.sources,
  });

  final String id;
  final String name;
  final List<LegadoSource> sources;

  int get total => sources.length;
  bool get packEnabled =>
      sources.isEmpty || sources.first.packEnabled;
  int get enabledCount => sources.where((s) => s.enabled).length;
  int get effectiveCount =>
      sources.where((s) => s.effectiveEnabled).length;
  int get explorableCount => sources
      .where((s) => s.effectiveEnabled && s.explorable)
      .length;
}

/// 按包分组：包按首次出现顺序（导入顺序），未分组垫底。
List<LegadoSourcePack> groupLegadoPacks(List<LegadoSource> sources) {
  final order = <String>[];
  final byId = <String, List<LegadoSource>>{};
  final names = <String, String>{};
  for (final s in sources) {
    if (!byId.containsKey(s.packId)) {
      order.add(s.packId);
      byId[s.packId] = [];
      names[s.packId] = s.packName;
    }
    byId[s.packId]!.add(s);
  }
  // 未分组垫底（不用 sort：Dart sort 不稳定会打乱包顺序）
  if (order.remove('')) order.add('');
  return [
    for (final id in order)
      LegadoSourcePack(id: id, name: names[id]!, sources: byId[id]!),
  ];
}

/// 搜索/发现结果里的一本书（尚未拉详情）。
class LegadoBook {
  LegadoBook({
    required this.source,
    required this.name,
    this.author = '',
    this.coverUrl = '',
    this.intro = '',
    this.kind = '',
    this.lastChapter = '',
    this.wordCount = '',
    required this.bookUrl,
    this.tocUrl = '',
    List<String> downloadUrls = const [],
    this.canReName = false,
  }) : _downloadUrls = normalizeDownloadUrls(downloadUrls);

  final LegadoSource source;
  String name;
  String author;
  String coverUrl;
  String intro;
  String kind;
  String lastChapter;
  String wordCount;
  String bookUrl;
  String tocUrl;

  /// ruleBookInfo.downloadUrls：文件类源的下载地址（详情页展示/复制）。
  /// 赋值统一归一：带 `,{...}` 选项的地址不被逗号切碎、
  /// 已切碎的选项碎片拼回/丢弃（见 normalizeDownloadUrls），
  /// 详情拉取、书架存量、校验探活拿到同一口径。
  List<String> _downloadUrls;
  List<String> get downloadUrls => _downloadUrls;
  set downloadUrls(List<String> urls) =>
      _downloadUrls = normalizeDownloadUrls(urls);

  /// ruleBookInfo.canReName：入书架后允许改名
  bool canReName;

  String get sourceName => source.name;

  /// 书的类型即源的类型（详情/搜索徽标与分发共用）。
  int get type => source.type;
  String get typeLabel => source.typeLabel;
  bool get isAudio => source.isAudio;
  bool get isComic => source.isComic;
  bool get isFile => source.isFile;
  bool get isVideo => source.isVideo;
}

/// 目录里的一章。
class LegadoChapter {
  const LegadoChapter({
    required this.title,
    required this.url,
    this.isVolume = false,
    this.isVip = false,
    this.isPay = false,
    this.updateTime = '',
  });

  final String title;
  final String url;
  final bool isVolume;

  /// ruleToc.isVip / isPay：VIP/付费章标记（目录徽标展示）
  final bool isVip;
  final bool isPay;

  /// ruleToc.updateTime：章节更新时间原文（目录副行展示）
  final String updateTime;

  LegadoChapter copyWith({
    String? title,
    String? url,
    bool? isVolume,
    bool? isVip,
    bool? isPay,
    String? updateTime,
  }) =>
      LegadoChapter(
        title: title ?? this.title,
        url: url ?? this.url,
        isVolume: isVolume ?? this.isVolume,
        isVip: isVip ?? this.isVip,
        isPay: isPay ?? this.isPay,
        updateTime: updateTime ?? this.updateTime,
      );
}

/// 发现分类一项。
class LegadoExploreItem {
  const LegadoExploreItem({required this.title, required this.url});

  final String title;
  final String url;
}

class LegadoException implements Exception {
  LegadoException(this.message);
  final String message;
  @override
  String toString() => message;
}
