/// 洛雪（LX）音源数据模型（CMplayer Pro 音乐）。
///
/// 平台键与 LX Music 自定义源协议一致：kw 酷我 / tx QQ / wy 网易云 /
/// kg 酷狗 / mg 咪咕 / local 本地。搜索侧先做 kw/tx/wy 三平台
/// （lx_search_service.dart），音源声明可含全部平台。
abstract final class LxPlatform {
  static const kw = 'kw';
  static const tx = 'tx';
  static const wy = 'wy';
  static const kg = 'kg';
  static const mg = 'mg';
  static const local = 'local';
  static const qs = 'qs';
  static const jo = 'jo';
  static const joox = 'joox';
  static const bl = 'bl';
  static const bili = 'bili';
  static const ytb = 'ytb';
  static const xm = 'xm';
  static const sd = 'sd';

  static const names = <String, String>{
    kw: '酷我',
    tx: 'QQ音乐',
    wy: '网易云',
    kg: '酷狗',
    mg: '咪咕',
    local: '本地',
    qs: '汽水',
    jo: 'JOOX',
    joox: 'JOOX',
    bl: '哔哩哔哩',
    bili: '哔哩哔哩',
    ytb: 'YouTube',
    xm: '喜马拉雅',
  };

  static String nameOf(String key) => names[key] ?? key;

  /// 源切换钮两字名（xu 2026-12-14：名字做成音乐的名字，两个字）
  static const shortNames = <String, String>{
    kw: '酷我',
    tx: 'QQ',
    wy: '网易',
    kg: '酷狗',
    mg: '咪咕',
    local: '本地',
    qs: '汽水',
    jo: 'JOOX',
    joox: 'JOOX',
    bl: '哔哩',
    bili: '哔哩',
    ytb: 'YouTube',
    xm: '喜马',
  };

  static String shortNameOf(String key) => shortNames[key] ?? key;

  /// 源切换下拉全名
  static const fullNames = <String, String>{
    kw: '酷我音乐',
    tx: 'QQ音乐',
    wy: '网易云音乐',
    kg: '酷狗音乐',
    mg: '咪咕音乐',
    local: '本地音乐',
    qs: '汽水音乐',
    jo: 'JOOX音乐',
    joox: 'JOOX音乐',
    bl: '哔哩哔哩',
    bili: '哔哩哔哩',
    ytb: 'YouTube',
    xm: '喜马拉雅',
  };

  static String fullNameOf(String key) => fullNames[key] ?? nameOf(key);
}

/// LX 协议 musicInfo：搜索结果归一化形态，字段名对齐 LX Music 内部
/// musicInfo（音源 handler 里 `info.musicInfo.songmid/name/singer/...`
/// 直接读）。[raw] 保留平台原始附加字段（strMediaMid/hash 等），
/// 序列化时平铺合并，音源拿到的是完整对象。
class LxMusicInfo {
  const LxMusicInfo({
    required this.source,
    required this.songmid,
    required this.name,
    required this.singer,
    this.albumName = '',
    this.albumId = '',
    this.albumMid = '',
    this.interval = '',
    this.durationSec = 0,
    this.img = '',
    this.qualitys = const [],
    this.raw = const {},
  });

  /// 平台键（kw/tx/wy/...）
  final String source;

  /// 平台歌曲 id（kw=rid 数字串，tx=mid，wy=id 数字串）
  final String songmid;
  final String name;
  final String singer;
  final String albumName;
  final String albumId;
  final String albumMid;

  /// 时长文本 mm:ss（LX 内部形态）
  final String interval;
  final int durationSec;

  /// 封面图 URL（可空，pic action 兜底）
  final String img;

  /// 该曲可用音质（平台搜索侧探得，如 ['128k','320k','flac']）
  final List<String> qualitys;

  /// 平台附加字段（songId/strMediaMid/hash/types/_types 等）
  final Map<String, Object?> raw;

  /// 发给音源 handler 的 musicInfo 对象（LX 内部字段全量）。
  Map<String, Object?> toMusicInfoJson() {
    final types = qualitys
        .map((q) => <String, Object?>{'type': q, 'size': null})
        .toList();
    return <String, Object?>{
      ...raw,
      'source': source,
      'songmid': songmid,
      'name': name,
      'singer': singer,
      'albumName': albumName,
      'albumId': albumId,
      if (albumMid.isNotEmpty) 'albumMid': albumMid,
      'interval': interval,
      'img': img.isEmpty ? null : img,
      'types': types,
      '_types': <String, Object?>{
        for (final q in qualitys) q: <String, Object?>{'size': null},
      },
      'typeUrl': <String, Object?>{},
    };
  }

  /// 去重键（自建歌单/播放历史同曲判定）
  String get dedupeKey => '$source:$songmid';

  /// 持久化形态（自建歌单/播放历史存 Pref JSON）：重播所需字段全量，
  /// 含 [raw]（strMediaMid/hash 等音源解析素材），回来即可再解析。
  Map<String, Object?> toJson() => {
        'source': source,
        'songmid': songmid,
        'name': name,
        'singer': singer,
        'albumName': albumName,
        'albumId': albumId,
        'albumMid': albumMid,
        'interval': interval,
        'durationSec': durationSec,
        'img': img,
        'qualitys': qualitys,
        'raw': raw,
      };

  static LxMusicInfo fromJson(Map<dynamic, dynamic> j) {
    String s(String k) => j[k]?.toString() ?? '';
    final rawQualitys = j['qualitys'];
    final rawExtra = j['raw'];
    return LxMusicInfo(
      source: s('source'),
      songmid: s('songmid'),
      name: s('name'),
      singer: s('singer'),
      albumName: s('albumName'),
      albumId: s('albumId'),
      albumMid: s('albumMid'),
      interval: s('interval'),
      durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
      img: s('img'),
      qualitys: rawQualitys is List
          ? rawQualitys.map((e) => e.toString()).toList()
          : const [],
      raw: rawExtra is Map ? _deepMap(rawExtra) : const {},
    );
  }

  /// Hive/JSON 回来的嵌套 Map 是 `Map<dynamic, dynamic>`，深转成
  /// `Map<String, Object?>`，音源 handler 拿到与搜索侧同构的对象。
  static Map<String, Object?> _deepMap(Map<dynamic, dynamic> m) => {
        for (final e in m.entries) e.key.toString(): _deepValue(e.value),
      };

  static Object? _deepValue(Object? v) {
    if (v is Map) return _deepMap(v);
    if (v is List) return v.map(_deepValue).toList();
    return v;
  }
}

/// 音源 inited 时声明的单个平台能力（sources[平台键]）。
class LxDeclaredSource {
  const LxDeclaredSource({
    required this.key,
    required this.name,
    required this.actions,
    required this.qualitys,
  });

  final String key;
  final String name;

  /// musicUrl / lyric / pic 子集
  final List<String> actions;

  /// 128k/320k/flac/flac24bit/...（样本里有字符串与 {type,label}
  /// 两种形态，解析时统一成字符串）
  final List<String> qualitys;

  bool supports(String action) => actions.contains(action);

  Map<String, Object?> toJson() => {
        'key': key,
        'name': name,
        'actions': actions,
        'qualitys': qualitys,
      };

  static LxDeclaredSource fromJson(Map<dynamic, dynamic> j) =>
      LxDeclaredSource(
        key: j['key']?.toString() ?? '',
        name: j['name']?.toString() ?? '',
        actions: _strList(j['actions']),
        qualitys: _strList(j['qualitys']),
      );

  static List<String> _strList(Object? v) =>
      v is List ? v.map((e) => e.toString()).toList() : const [];
}

/// lyric action 返回（字符串形态已归一到 [lyric]）。
class LxLyric {
  const LxLyric({required this.lyric, this.tlyric, this.rlyric, this.lxlyric});

  final String lyric;
  final String? tlyric;
  final String? rlyric;
  final String? lxlyric;

  bool get isEmpty => lyric.trim().isEmpty;
}

/// musicUrl action 解析产物：直链 + 可选附带歌词/封面/请求头
/// （部分聚合源返回 {url, lyric, cover, headers} 对象形态，
/// 见星海样本；headers 是防盗链凭据，丢了起播/下载直接 403）。
class LxMusicUrlResult {
  const LxMusicUrlResult({
    required this.url,
    this.lyric,
    this.pic,
    this.headers = const {},
  });

  final String url;
  final String? lyric;
  final String? pic;
  final Map<String, String> headers;
}

/// 音质档位序（低→高）：降级挑选与菜单排序共用真源
const lxQualityOrder = [
  '128k', '192k', '320k', 'flac', 'flac24bit', 'hires', 'master',
];

String lxQualityLabel(String q) => switch (q) {
      '128k' => '标准 128k',
      '192k' => '较高 192k',
      '320k' => '高品质 320k',
      'flac' => '无损 FLAC',
      'flac24bit' => 'Hi-Res FLAC',
      'hires' => 'Hi-Res',
      'master' => '母带 Master',
      _ => q,
    };

/// 按曲挑音质：所选档可用就用它；不可用取不高于所选的最高档
/// （旧实现取列表最后一档，qualitys 未排序/含更高档时会反向
/// 升级到用户没选的档，流量与解析失败率一起涨）；全高于所选
/// 才取最低档。qualitys 为空（未探明）原样返回所选。
String lxPickQuality(List<String> qualitys, String wanted) {
  if (qualitys.isEmpty || qualitys.contains(wanted)) return wanted;
  int rank(String q) {
    final i = lxQualityOrder.indexOf(q);
    return i < 0 ? lxQualityOrder.length : i;
  }

  final sorted = [...qualitys]..sort((a, b) => rank(a).compareTo(rank(b)));
  var pick = sorted.first;
  for (final q in sorted) {
    if (rank(q) <= rank(wanted)) pick = q;
  }
  return pick;
}
