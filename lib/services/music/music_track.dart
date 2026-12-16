import 'dart:convert' show utf8;

import 'package:crypto/crypto.dart' show md5;
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/utils/local_path.dart';

/// 音频直链后缀白名单（docs/music/MUSIC-PLAYER-DESIGN.md §六）。
///
/// 注意**不含裸 .mp4**：视频源直链最大类就是 .mp4，纳入后缀判定会把
/// 「开关开+普通影视」误分流进音乐播放器。设计写的「mp4(a)」按 m4a
/// 容器语义理解；音乐源若给裸 .mp4 音频，由内核起播后 `isAudioTrack`
/// 判真走兜底接管（DetailController 单点，不在此判定）
const Set<String> kMusicAudioExt = {
  'mp3', 'aac', 'm4a', 'flac', 'wav', 'ogg', 'opus', 'wma',
  // 本地文件夹导入补齐（2026-12-14 xu：自己选文件夹导音乐，格式全要）：
  // ape 无损 / dsf·dff DSD / mka Matroska 音频 / aiff·aif / amr 录音，
  // 均为纯音频后缀，纳入 URL 判定不会误伤影视直链
  'ape', 'dsf', 'dff', 'mka', 'aiff', 'aif', 'amr',
};

/// URL 音频后缀判定（设计 §六 判定链第 2 步）：剥 query、小写、取 path
/// 尾段后缀命中白名单。命中返回后缀，未命中返回 null。
///
/// 容错：非法 URI（纯文本/源内标识）按原文取尾缀段——部分源直链带
/// 中文路径 Uri.parse 不炸但 path 不保真，lastIndexOf('.') 判定对两种
/// 形态一致
String? musicAudioExtOf(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return null;
  var path = trimmed;
  final q = path.indexOf('?');
  if (q >= 0) path = path.substring(0, q);
  final h = path.indexOf('#');
  if (h >= 0) path = path.substring(0, h);
  final slash = path.lastIndexOf('/');
  if (slash >= 0) path = path.substring(slash + 1);
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot == path.length - 1) return null;
  final ext = path.substring(dot + 1).toLowerCase();
  return kMusicAudioExt.contains(ext) ? ext : null;
}

/// 收藏/去重键：url md5（设计 §五——Hive 盒 key 天然去重）
String musicTrackId(String url) => md5.convert(utf8.encode(url)).toString();

/// 本地文件名解析（我的音乐升级 §4.4，纯函数）：`歌手 - 歌名.mp3` →
/// (title: 歌名, artist: 歌手)；无 ` - ` 分隔 → (歌名, '本地音乐')。
/// 下划线/点分隔不做猜测（误切率高，宁缺毋滥）。容忍传入全路径
/// （内部剥目录与扩展名）；空名兜底「未知曲目」。
(String title, String artist) parseLocalMusicName(String basename) {
  var name = basename.trim();
  final slash = name.lastIndexOf('/');
  if (slash >= 0) name = name.substring(slash + 1);
  final dot = name.lastIndexOf('.');
  if (dot > 0) name = name.substring(0, dot);
  name = name.trim();
  final sep = name.indexOf(' - ');
  if (sep > 0) {
    final artist = name.substring(0, sep).trim();
    final title = name.substring(sep + 3).trim();
    if (artist.isNotEmpty && title.isNotEmpty) return (title, artist);
  }
  return (name.isEmpty ? '未知曲目' : name, '本地音乐');
}

/// 懒解析占位标记（设计 §三「整季懒解析入队」）：pending 非空 = 占位轨道，
/// 播到本轨才走 resolver 实解析；解析素材存轨道的 resolveUrl/lineName 字段
class PendingResolve {
  final String url;
  const PendingResolve({required this.url});
}

/// 音乐轨道（解析产物纯数据，可跨 isolate 传递；docs/music/MUSIC-PLAYER-DESIGN.md §五）
class MusicTrack {
  /// url md5（去重键）
  final String id;

  /// 已解析：音频直链；未解析（占位）：原始选集 url
  final String url;

  /// 防盗链请求头（Referer/UA），收藏完整保留
  final Map<String, String> headers;

  /// 选集名 → 歌名
  final String title;

  /// 剧名 · 源名
  final String artist;

  final String? cover;

  /// 实解析后回填（毫秒，0=未知）
  final int durationMs;

  /// 'siteKey:vodId'（回跳详情页）
  final String? vodKey;

  /// 源选集序
  final int? episodeIndex;

  /// 音频后缀（白名单命中时的后缀；isAudioTrack 兜底接管时为 ''）
  final String audioExt;

  final DateTime addedAt;

  /// 懒解析素材（设计 §四「整季懒解析入队」）：null=已解析直链轨道；
  /// 非 null=占位轨道，播到本轨才走 resolver 实解析并回填
  final PendingResolve? pending;

  /// 解析产物非音频直链 → 置灰自动跳过（设计 §三）
  final bool dead;

  /// 失效检测（「我的音乐」起播 404 置灰标记，不自动删除；设计 §六-5）
  final bool broken;

  /// 源三元组（懒解析 + 源名标签；占位轨道必有）
  final String? siteKey;
  final String? siteName;
  final String? siteApi;
  final String? siteExt;

  /// 剧名（回跳详情页显示）
  final String? vodName;

  /// 懒解析待办（占位轨道）：原始选集 url + 线路名
  final String? resolveUrl;
  final String? lineName;

  /// mergeList 合并条目 id（docs/t4/MERGE-LIST-DESIGN.md §三）：merge 线路的
  /// 选集 url 暂存条目 vodId，懒解析需先 detail 换真再 resolve
  /// （MusicController._resolvePending 与 DetailController._resolveMergePlayUrl
  /// 同构）；非 merge 恒 null
  final String? mergeVodId;

  /// 源运行时类型（T4Site.sourceType 原样：t4/py-online/py-local/qjs-*/drpy3-*/cms*）。
  /// 懒解析重建 T4Site 必须带回——引擎类源靠它分发解析通道，丢了会把 py/qjs
  /// 等源的解析打到 HTTP 直连上必败（连播整队跳歌，2026-10-08）。随收藏/历史 JSON 落盘（直链失效再解析凭据）
  final String? sourceType;

  /// LRC 歌词原文（音乐源 lazy 直链产物附带；null/空 = 无歌词，播放页
  /// 不出歌词入口）。随收藏持久化
  final String lrc;

  /// 洛雪懒解析素材（Pro 搜歌整列入队）：pending 非空且本字段非空 =
  /// 播到本轨才用洛雪音源解析直链（MusicController._resolvePending
  /// 分流），不走 T4 resolver。随收藏/历史 JSON 落盘
  final LxMusicInfo? lxInfo;

  /// 洛雪解析音质档（入队时用户所选 128k/320k/flac，解析时按曲降级）
  final String lxQuality;

  MusicTrack({
    required this.id,
    required this.url,
    this.headers = const {},
    required this.title,
    this.artist = '',
    this.cover,
    this.durationMs = 0,
    this.vodKey,
    this.episodeIndex,
    this.audioExt = '',
    DateTime? addedAt,
    this.pending,
    this.dead = false,
    this.broken = false,
    this.siteKey,
    this.siteName,
    this.siteApi,
    this.siteExt,
    this.vodName,
    this.resolveUrl,
    this.lineName,
    this.mergeVodId,
    this.sourceType,
    this.lrc = '',
    this.lxInfo,
    this.lxQuality = '320k',
  }) : addedAt = addedAt ?? DateTime.now();

  /// 已解析音频直链（收藏判定链第 1+2 步：direct 产物在构造时已保证）
  bool get isResolved => pending == null;

  /// 本地轨判定（升级篇 §4.1）：url 为本地文件引用（file:// 头或裸
  /// 绝对路径，lib/utils/local_path.dart）的已解析直链轨道，
  /// 与在线轨共用同一条播放链（双核 file:// 分支装载）
  bool get isLocal => isLocalFileRef(url);

  /// 可收藏 = 已解析音频直链且非本地（本地轨已在本地分区，收藏是自引用；
  /// 升级篇 §4.1——url 非空会误判可收藏，须显式排除）。下载入口同判
  bool get canFavorite =>
      isResolved && !dead && url.isNotEmpty && !isLocal;

  /// 懒解析成功后的回填副本（url 覆盖为直链，pending 清空）：
  /// [lrc] 歌词与 [pic] 单曲封面随直链产物回填（pic 非空才覆盖专辑大图）
  MusicTrack resolved({
    required String url,
    Map<String, String> headers = const {},
    String audioExt = '',
    int durationMs = 0,
    String lrc = '',
    String pic = '',
  }) =>
      MusicTrack(
        id: musicTrackId(url),
        url: url,
        headers: headers,
        title: title,
        artist: artist,
        cover: pic.isNotEmpty ? pic : cover,
        durationMs: durationMs,
        vodKey: vodKey,
        episodeIndex: episodeIndex,
        audioExt: audioExt,
        addedAt: addedAt,
        dead: false,
        siteKey: siteKey,
        siteName: siteName,
        siteApi: siteApi,
        siteExt: siteExt,
        vodName: vodName,
        // 解析素材与源运行时类型随副本保留：直链失效时仍有再解析凭据，
        // 重建 T4Site 时 sourceType 不丢（引擎类源解析通道分发依据）
        resolveUrl: resolveUrl,
        lineName: lineName,
        mergeVodId: mergeVodId,
        sourceType: sourceType,
        lrc: lrc,
        lxInfo: lxInfo,
        lxQuality: lxQuality,
      );

  /// 只换歌词的副本（歌词后台回填用）：dead/broken/pending
  /// 原样保留——旧回填走 resolved() 会把已置灰/失效轨复活、
  /// 把占位轨误标已解析（审计：歌词回填误改）
  MusicTrack copyWithLrc(String lrc) => MusicTrack(
        id: id,
        url: url,
        headers: headers,
        title: title,
        artist: artist,
        cover: cover,
        durationMs: durationMs,
        vodKey: vodKey,
        episodeIndex: episodeIndex,
        audioExt: audioExt,
        addedAt: addedAt,
        pending: pending,
        dead: dead,
        broken: broken,
        siteKey: siteKey,
        siteName: siteName,
        siteApi: siteApi,
        siteExt: siteExt,
        vodName: vodName,
        resolveUrl: resolveUrl,
        lineName: lineName,
        mergeVodId: mergeVodId,
        sourceType: sourceType,
        lrc: lrc,
        lxInfo: lxInfo,
        lxQuality: lxQuality,
      );

  /// 懒解析产物非音频 → 置灰副本（自动跳过）
  MusicTrack get asDead => MusicTrack(
        id: id,
        url: url,
        headers: headers,
        title: title,
        artist: artist,
        cover: cover,
        durationMs: durationMs,
        vodKey: vodKey,
        episodeIndex: episodeIndex,
        audioExt: audioExt,
        addedAt: addedAt,
        pending: pending,
        dead: true,
        siteKey: siteKey,
        siteName: siteName,
        siteApi: siteApi,
        siteExt: siteExt,
        vodName: vodName,
        resolveUrl: resolveUrl,
        lineName: lineName,
        mergeVodId: mergeVodId,
        sourceType: sourceType,
        lxInfo: lxInfo,
        lxQuality: lxQuality,
      );

  /// 起播失败置灰副本（失效检测，不自动删除）
  MusicTrack get asBroken => MusicTrack(
        id: id,
        url: url,
        headers: headers,
        title: title,
        artist: artist,
        cover: cover,
        durationMs: durationMs,
        vodKey: vodKey,
        episodeIndex: episodeIndex,
        audioExt: audioExt,
        addedAt: addedAt,
        pending: pending,
        dead: dead,
        broken: true,
        siteKey: siteKey,
        siteName: siteName,
        siteApi: siteApi,
        siteExt: siteExt,
        vodName: vodName,
        resolveUrl: resolveUrl,
        lineName: lineName,
        mergeVodId: mergeVodId,
        sourceType: sourceType,
        lxInfo: lxInfo,
        lxQuality: lxQuality,
      );

  /// 转回占位轨（收藏/历史重播用）：带再解析素材（洛雪
  /// lxInfo / 影视源 resolveUrl+siteApi / 书源音频 JSON）
  /// 时丢弃易失效的旧直链，播到本轨重新解析；本地轨与
  /// 无素材轨原样返回。旧实现收藏/历史存直链硬播，
  /// 直链过期整首失败（审计小项）。
  MusicTrack asPendingIfResolvable() {
    if (pending != null || isLocal) return this;
    final lx = lxInfo;
    final String seed;
    if (lx != null) {
      seed = 'lx://${lx.source}/${lx.songmid}';
    } else if ((resolveUrl?.isNotEmpty ?? false) &&
        ((siteApi?.isNotEmpty ?? false) || siteKey == 'legado')) {
      seed = resolveUrl!;
    } else {
      return this;
    }
    return MusicTrack(
      id: musicTrackId(seed),
      url: seed,
      title: title,
      artist: artist,
      cover: cover,
      durationMs: durationMs,
      vodKey: vodKey,
      episodeIndex: episodeIndex,
      addedAt: addedAt,
      pending: PendingResolve(url: seed),
      siteKey: siteKey,
      siteName: siteName,
      siteApi: siteApi,
      siteExt: siteExt,
      vodName: vodName,
      resolveUrl: resolveUrl,
      lineName: lineName,
      mergeVodId: mergeVodId,
      sourceType: sourceType,
      lrc: lrc,
      lxInfo: lxInfo,
      lxQuality: lxQuality,
    );
  }

  // ===== 序列化（收藏盒 JsonUtils.encode / parseStrict 消费）=====

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'headers': headers,
        'title': title,
        'artist': artist,
        'cover': cover,
        'durationMs': durationMs,
        'vodKey': vodKey,
        'episodeIndex': episodeIndex,
        'audioExt': audioExt,
        'addedAt': addedAt.millisecondsSinceEpoch,
        'broken': broken,
        'siteKey': siteKey,
        'siteName': siteName,
        'siteApi': siteApi,
        'siteExt': siteExt,
        'vodName': vodName,
        'lrc': lrc,
        // 再解析素材随收藏/历史落盘：直链过期后靠它重解析，
        // 不再只能硬播失效直链（审计：收藏/历史直链失效）
        'resolveUrl': resolveUrl,
        'lineName': lineName,
        'mergeVodId': mergeVodId,
        'sourceType': sourceType,
        'lxInfo': lxInfo?.toJson(),
        'lxQuality': lxQuality,
      };

  /// 收藏盒恢复（容忍缺字段；headers 键值一律转 String——Hive 反序列化
  /// 出来的嵌套 Map 是 `Map<dynamic, dynamic>`）
  static MusicTrack fromJson(Map<dynamic, dynamic> json) {
    String s(String k) => json[k]?.toString() ?? '';
    return MusicTrack(
      id: s('id'),
      url: s('url'),
      headers: (json['headers'] is Map)
          ? (json['headers'] as Map).map(
              (k, v) => MapEntry(k.toString(), v?.toString() ?? ''))
          : const {},
      title: s('title'),
      artist: s('artist'),
      cover: json['cover']?.toString(),
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      vodKey: json['vodKey']?.toString(),
      episodeIndex: (json['episodeIndex'] as num?)?.toInt(),
      audioExt: s('audioExt'),
      addedAt: DateTime.fromMillisecondsSinceEpoch(
          (json['addedAt'] as num?)?.toInt() ?? 0),
      siteKey: json['siteKey']?.toString(),
      siteName: json['siteName']?.toString(),
      siteApi: json['siteApi']?.toString(),
      siteExt: json['siteExt']?.toString(),
      vodName: json['vodName']?.toString(),
      broken: json['broken'] == true,
      lrc: s('lrc'),
      resolveUrl: json['resolveUrl']?.toString(),
      lineName: json['lineName']?.toString(),
      mergeVodId: json['mergeVodId']?.toString(),
      sourceType: json['sourceType']?.toString(),
      lxInfo: json['lxInfo'] is Map
          ? LxMusicInfo.fromJson(json['lxInfo'] as Map)
          : null,
      lxQuality: s('lxQuality').isEmpty ? '320k' : s('lxQuality'),
    );
  }
}
