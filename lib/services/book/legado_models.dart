/// 「阅读」(legado) 书源模型：用户自己导入的书源包解析产物。
/// 原始 JSON 整份保留在 [LegadoSource.raw]，规则字段按需取，
/// 导入/导出不丢源作者的任何字段。
class LegadoSource {
  LegadoSource(this.raw);

  final Map<String, dynamic> raw;

  String get name => _s('bookSourceName');
  String get url => _s('bookSourceUrl');
  String get group => _s('bookSourceGroup');
  int get type => (raw['bookSourceType'] as num?)?.toInt() ?? 0;
  int get weight => (raw['weight'] as num?)?.toInt() ?? 0;
  int get customOrder => (raw['customOrder'] as num?)?.toInt() ?? 0;
  bool get enabled => raw['enabled'] != false;
  set enabled(bool v) => raw['enabled'] = v;
  bool get enabledExplore => raw['enabledExplore'] != false;
  bool get cookieJar => raw['enabledCookieJar'] == true;
  String get searchUrl => _s('searchUrl');
  String get exploreUrl => _s('exploreUrl');
  String get header => _s('header');
  String get loginUrl => _s('loginUrl');
  String get bookUrlPattern => _s('bookUrlPattern');
  String get jsLib => _s('jsLib');
  String get concurrentRate => _s('concurrentRate');

  /// 唯一键：源地址（同址重复导入以新替旧）
  String get key => url;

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
  });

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

  String get sourceName => source.name;
}

/// 目录里的一章。
class LegadoChapter {
  const LegadoChapter({
    required this.title,
    required this.url,
    this.isVolume = false,
  });

  final String title;
  final String url;
  final bool isVolume;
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
