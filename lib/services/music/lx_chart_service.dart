import 'dart:convert' show base64, utf8;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/music/lx_host.dart' show LxException;
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_search_service.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 平台榜单/歌单引用（推荐页与歌单页共用）：点开后按
/// [platform] + [id] + [isChart] 拉歌曲列表。
class LxPlaylistRef {
  const LxPlaylistRef({
    required this.platform,
    required this.id,
    required this.name,
    this.cover = '',
    this.desc = '',
    this.playCount = 0,
    this.trackCount = 0,
    this.isChart = false,
    this.preview = const [],
  });

  /// 平台键 kw/tx/wy
  final String platform;

  /// 平台榜单/歌单 id（酷我榜单为 bang id）
  final String id;
  final String name;
  final String cover;
  final String desc;
  final int playCount;
  final int trackCount;

  /// true=排行榜，false=推荐歌单（详情端点不同）
  final bool isChart;

  /// 榜单前几名预览文案（「歌名 - 歌手」），无则空
  final List<String> preview;

  String get platformName => LxPlatform.nameOf(platform);

  LxPlaylistRef withCover(String c) => LxPlaylistRef(
        platform: platform,
        id: id,
        name: name,
        cover: c,
        desc: desc,
        playCount: playCount,
        trackCount: trackCount,
        isChart: isChart,
        preview: preview,
      );
}

/// 平台排行榜/推荐歌单/歌词直连（LX Music 本体同款公开端点，
/// 与 lx_search_service 同口径：搜索/榜单/歌单/歌词不走音源，
/// 由宿主直连平台；只有播放直链走用户导入的洛雪音源）。
///
/// 三平台端点均已实测可通（2026-12-14，普通 UA + Referer）：
/// 酷我 kbangserver 榜单 + wapi 推荐歌单 + nplserver 歌单详情；
/// QQ fcg_myqq_toplist + fcg_get_diss_by_tag + 旧版 songlist 形态详情；
/// 网易云 api/toplist/detail + api/personalized/playlist +
/// api/v6/playlist/detail。任一平台挂了只影响该平台分区，
/// 调用方按平台降级 + 重试。
abstract final class LxChartService {
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  /// 榜单歌曲上限（整列入队懒解析，不怕多；酷我榜 300 首全取）
  static const _songLimit = 300;

  static Future<String> _getText(
    String url, {
    Map<String, String> headers = const {},
  }) async {
    final client = AppHttpClient.create();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('user-agent', _ua);
      headers.forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
      }
      if (resp.statusCode != 200) {
        throw LxException('加载失败（HTTP ${resp.statusCode}）');
      }
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      client.close(force: true);
    }
  }

  static String _interval(int sec) {
    if (sec <= 0) return '';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String _unescapeHtml(String s) => s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');

  static int _intOf(Object? v) =>
      v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? 0;

  // ===== 对外入口 =====

  /// 某平台排行榜列表
  static Future<List<LxPlaylistRef>> fetchCharts(String platform) {
    return switch (platform) {
      LxPlatform.kw => _kwCharts(),
      LxPlatform.tx => _txCharts(),
      LxPlatform.wy => _wyCharts(),
      LxPlatform.kg => _kgCharts(),
      _ => _curatedWithCovers(platform, chart: true),
    };
  }

  /// 某平台推荐歌单列表
  /// [category] 分类名（热门/短视频/经典/情歌/伤感/怀旧）：
  /// 网易云按 cat、QQ 按 categoryId 真分类；酷我/酷狗无可用
  /// 分类端点（2026-12-14 实测），回落热门推荐。
  static Future<List<LxPlaylistRef>> fetchRecommendPlaylists(
    String platform, {
    String category = '热门',
  }) {
    return switch (platform) {
      // 酷我/酷狗无分类端点：非热门分类走该平台关键词精选卡，
      // 分类芯片不再点了没变化（审计：分类芯片无效）
      LxPlatform.kw => category == '热门'
          ? _kwPlaylists()
          : _curatedWithCovers(platform, chart: false, category: category),
      LxPlatform.tx => _txPlaylists(category),
      LxPlatform.wy => _wyPlaylists(category),
      LxPlatform.kg => category == '热门'
          ? _kgPlaylistsOrCurated()
          : _curatedWithCovers(platform, chart: false, category: category),
      _ => _curatedWithCovers(platform, chart: false, category: category),
    };
  }

  /// 榜单/歌单歌曲列表（归一为 LxMusicInfo，点播走洛雪懒解析队列）
  static Future<List<LxMusicInfo>> fetchSongs(LxPlaylistRef ref) {
    // 精选关键词卡（id=kw:词）一律走该平台搜索，含酷狗兜底卡
    if (ref.id.startsWith('kw:')) {
      final word = ref.id.substring(3);
      if (ref.platform == LxPlatform.local) {
        // 全部本地歌曲取全量（本地搜索分页 30/页，逐页拼齐）
        return () async {
          final out = <LxMusicInfo>[];
          for (var page = 1;; page++) {
            final batch = await LxSearchService.search(
                ref.platform, word,
                page: page);
            out.addAll(batch);
            if (batch.length < LxSearchService.pageSize) break;
          }
          return out;
        }();
      }
      return LxSearchService.search(ref.platform, word);
    }
    return switch (ref.platform) {
      LxPlatform.kw => ref.isChart ? _kwBangSongs(ref.id) : _kwPlaylistSongs(ref.id),
      LxPlatform.tx => ref.isChart ? _txTopSongs(ref.id) : _txDissSongs(ref.id),
      LxPlatform.wy => _wyPlaylistSongs(ref.id),
      LxPlatform.kg =>
        ref.isChart ? _kgRankSongs(ref.id) : _kgPlaylistSongs(ref.id),
      _ => Future.value(const <LxMusicInfo>[]),
    };
  }

  /// 无公开榜单/歌单端点的平台（mg/qs/jo/joox/bl/sd/未知/
  /// local，xu 2026-12-16 全部接上）：给精选关键词入口，
  /// 点开走该平台搜索（音源 search 动作/公开端点/本地过滤），
  /// 页面有内容、能播，不再报错。local 入口搜本地曲目。
  static List<LxPlaylistRef> _curatedRefs(String platform,
      {required bool chart, String category = '热门'}) {
    if (platform == LxPlatform.local) {
      return const [
        LxPlaylistRef(
            platform: LxPlatform.local,
            id: 'kw:',
            name: '全部本地歌曲',
            desc: '本地曲目',
            isChart: true),
      ];
    }
    final name = LxPlatform.nameOf(platform);
    // 分类芯片选中的词排第一且只出该类精选，芯片才真有效
    final words = chart
        ? const ['热门歌曲', '流行音乐', '抖音热歌', '经典老歌', '伤感情歌']
        : category == '热门'
            ? const ['热门', '短视频', '经典', '情歌', '伤感', '怀旧']
            : [category, '$category歌曲', '$category音乐', '$category歌单'];
    return [
      for (final w in words)
        LxPlaylistRef(
          platform: platform,
          id: 'kw:$w',
          name: '$name · $w',
          desc: chart ? '按「$w」精选' : '「$w」精选歌单',
          isChart: chart,
        ),
    ];
  }

  /// 关键词卡封面缓存：word -> 封面 URL（只缓存成功，
  /// 失败不缓存、下次进页重试，不再一次没命中永久灰）
  static final _coverCache = <String, String>{};

  /// 精选关键词卡填封面（0.0.35 定罪修复：0.0.34 只搜本
  /// 平台，咪咕/汽水/哔哩/YouTube/喜马拉雅搜索常无图或
  /// 失败，卡片仍灰）：兜底链 本平台搜词首条图 → 跨平台
  /// 酷我/网易/QQ 并行搜同词首条图 → 仍无则 UI 层彩色
  /// 渐变封面卡（LxCoverBox），绝不再灰色音符占位。
  /// 精选封面后台补齐完成回调（页面层注册，补到封面后刷新
  /// 卡片；首屏不等封面——审计：精选首屏封面拖住，旧实现
  /// 每卡串行搜图最坏十几秒才出列表）
  static void Function()? onCuratedCoversFilled;

  static Future<List<LxPlaylistRef>> _curatedWithCovers(String platform,
      {required bool chart, String category = '热门'}) async {
    final refs = _curatedRefs(platform, chart: chart, category: category);
    if (platform == LxPlatform.local) return refs;
    // 缓存命中的封面直接带上，其余先出渐变卡、后台补
    final immediate = [
      for (final ref in refs)
        (_coverCache[ref.id.substring(3)] ?? '').isEmpty
            ? ref
            : ref.withCover(_coverCache[ref.id.substring(3)]!),
    ];
    final missing = immediate.any((r) => r.cover.isEmpty);
    if (missing) {
      // 后台补封面进缓存后通知页面重拉（重拉走缓存即时返回）
      () async {
        final filled = await _fillCuratedCovers(platform, refs);
        // 只在真补到新封面时通知，补不到不回调防重拉死循环
        if (filled > 0) onCuratedCoversFilled?.call();
      }();
    }
    return immediate;
  }

  static Future<int> _fillCuratedCovers(
      String platform, List<LxPlaylistRef> refs) async {
    final out = List<LxPlaylistRef>.of(refs);
    var newlyFilled = 0;
    var next = 0;
    Future<void> worker() async {
      while (next < out.length) {
        final i = next++;
        final ref = out[i];
        final word = ref.id.substring(3);
        var cover = _coverCache[word] ?? '';
        if (cover.isEmpty) {
          cover = await _searchCover(platform, word);
          if (cover.isEmpty) {
            final hits = await Future.wait([
              for (final p in [LxPlatform.kw, LxPlatform.wy, LxPlatform.tx])
                if (p != platform) _searchCover(p, word),
            ]);
            cover = hits.firstWhere((e) => e.isNotEmpty, orElse: () => '');
          }
          if (cover.isNotEmpty) {
            _coverCache[word] = cover;
            newlyFilled++;
          }
        }
        if (cover.isNotEmpty) out[i] = ref.withCover(cover);
      }
    }

    await Future.wait([for (var i = 0; i < 3; i++) worker()]);
    return newlyFilled;
  }

  /// 搜词取首条带图结果封面，失败/无图回空串不抛
  static Future<String> _searchCover(String platform, String word) async {
    try {
      final songs = await LxSearchService.search(platform, word)
          .timeout(const Duration(seconds: 8));
      for (final song in songs) {
        if (song.img.isNotEmpty) return song.img;
      }
    } catch (_) {}
    return '';
  }

  /// 酷狗歌单端点挂了走精选关键词兜底出内容（带封面），
  /// 不整页报错；重试入口在页面层照常保留
  static Future<List<LxPlaylistRef>> _kgPlaylistsOrCurated() async {
    try {
      final list = await _kgPlaylists();
      if (list.isNotEmpty) return list;
    } catch (_) {
      // 落到精选兜底
    }
    return _curatedWithCovers(LxPlatform.kg, chart: false);
  }

  /// 从网络歌单导入（Pro 0.0.10）：[input] 为歌单链接或 id，
  /// 按平台解析 id 后拉歌单名/描述/封面 + 歌曲列表。
  /// 网易云/QQ/酷我/酷狗详情端点实测可通（酷狗 special/song +
  /// special/info 2026-12-15 curl 实测）；咪咕歌单端点实测
  /// 无可用（路由不支持/301），如实抛「暂不支持」不造假。
  static Future<({String name, String desc, String cover, List<LxMusicInfo> songs})>
      fetchNetworkPlaylist(String platform, String input) {
    if (platform == LxPlatform.mg) {
      throw const LxException('咪咕歌单暂时不支持导入，可先在咪咕里收藏单曲');
    }
    final id = parsePlaylistId(platform, input);
    if (id.isEmpty) {
      throw LxException(
          '没认出${LxPlatform.fullNameOf(platform)}歌单链接或 id');
    }
    return switch (platform) {
      LxPlatform.wy => _wyNetworkPlaylist(id),
      LxPlatform.tx => _txNetworkPlaylist(id),
      LxPlatform.kw => _kwNetworkPlaylist(id),
      LxPlatform.kg => _kgNetworkPlaylist(id),
      _ => throw LxException('暂不支持${LxPlatform.nameOf(platform)}歌单导入'),
    };
  }

  /// 歌单链接/id 解析：纯数字 id 直用；链接按平台参数名提取
  /// （网易云 id=、QQ disstid=/playlist/、酷我 pid=/playlist_detail/、
  /// 酷狗 specialid=/special/single/），兜底取链接里最长数字串。
  static String parsePlaylistId(String platform, String input) {
    final text = input.trim();
    if (text.isEmpty) return '';
    if (RegExp(r'^\d+$').hasMatch(text)) return text;
    final patterns = switch (platform) {
      LxPlatform.wy => [r'[?&]id=(\d+)', r'/playlist/(\d+)'],
      LxPlatform.tx => [r'disstid=(\d+)', r'/playlist/(\d+)', r'[?&]id=(\d+)'],
      LxPlatform.kw => [r'playlist_detail/(\d+)', r'[?&]pid=(\d+)'],
      LxPlatform.kg => [r'special/single/(\d+)', r'specialid=(\d+)'],
      _ => const <String>[],
    };
    for (final p in patterns) {
      final m = RegExp(p).firstMatch(text);
      if (m != null) return m.group(1)!;
    }
    final digits = RegExp(r'\d{4,}').allMatches(text).toList()
      ..sort((a, b) => b.group(0)!.length.compareTo(a.group(0)!.length));
    return digits.isEmpty ? '' : digits.first.group(0)!;
  }

  static Future<({String name, String desc, String cover, List<LxMusicInfo> songs})>
      _wyNetworkPlaylist(String id) async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/v6/playlist/detail?id=$id&n=1000',
      headers: _wyHeaders,
    ));
    final playlist = json?['playlist'];
    if (playlist is! Map) {
      throw const LxException('歌单加载失败，请确认链接或 id');
    }
    final tracks = playlist['tracks'];
    final songs = tracks is List
        ? [
            for (final item in tracks.whereType<Map>())
              if ((item['id']?.toString() ?? '').isNotEmpty) _wySong(item),
          ]
        : <LxMusicInfo>[];
    if (songs.isEmpty) throw const LxException('这个歌单暂时没有歌曲');
    return (
      name: playlist['name']?.toString() ?? '网易云歌单',
      desc: playlist['description']?.toString() ?? '',
      cover: playlist['coverImgUrl']?.toString() ?? '',
      songs: songs,
    );
  }

  static Future<({String name, String desc, String cover, List<LxMusicInfo> songs})>
      _txNetworkPlaylist(String id) async {
    final url = 'https://c.y.qq.com/qzone/fcg-bin/'
        'fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0'
        '&disstid=$id&format=json&g_tk=5381&loginUin=0&hostUin=0'
        '&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json'
        '&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://y.qq.com/n/yqq/playlist',
    }));
    final cdlist = json?['cdlist'];
    final first = cdlist is List && cdlist.isNotEmpty ? cdlist.first : null;
    if (first is! Map) {
      throw const LxException('歌单加载失败，请确认链接或 id');
    }
    final list = first['songlist'];
    final songs = list is List
        ? [
            for (final item in list.whereType<Map>()) _txOldSong(item),
          ].where((e) => e.songmid.isNotEmpty).toList()
        : <LxMusicInfo>[];
    if (songs.isEmpty) throw const LxException('这个歌单暂时没有歌曲');
    return (
      name: _unescapeHtml(first['dissname']?.toString() ?? 'QQ音乐歌单'),
      desc: _unescapeHtml(first['desc']?.toString() ?? ''),
      cover: first['logo']?.toString() ?? '',
      songs: songs,
    );
  }

  static Future<({String name, String desc, String cover, List<LxMusicInfo> songs})>
      _kwNetworkPlaylist(String id) async {
    final url = 'http://nplserver.kuwo.cn/pl.svc?op=getlistinfo'
        '&pid=$id&pn=0&rn=1000&encode=utf8&keyset=pl2012'
        '&identity=kuwo&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1';
    final json = JsonUtils.parseMap(await _getText(url));
    final list = json?['musiclist'];
    if (list is! List) {
      throw const LxException('歌单加载失败，请确认链接或 id');
    }
    final songs = [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _kwPlaylistSong(item),
    ];
    if (songs.isEmpty) throw const LxException('这个歌单暂时没有歌曲');
    final title = _unescapeHtml(json?['title']?.toString() ?? '');
    return (
      name: title.isEmpty ? '酷我歌单' : title,
      desc: _unescapeHtml(json?['info']?.toString() ?? ''),
      cover: json?['pic']?.toString() ?? '',
      songs: songs,
    );
  }

  static Future<({String name, String desc, String cover, List<LxMusicInfo> songs})>
      _kgNetworkPlaylist(String id) async {
    final songs = await _kgPlaylistSongs(id);
    if (songs.isEmpty) throw const LxException('这个歌单暂时没有歌曲');
    var name = '酷狗歌单';
    var desc = '';
    var cover = '';
    try {
      final json = _kgJson(await _getText(
        'http://mobilecdnbj.kugou.com/api/v3/special/info'
        '?version=9108&specialid=$id&plat=0&area_code=1',
      ));
      final data = json?['data'];
      if (data is Map) {
        final specialName = data['specialname']?.toString() ?? '';
        if (specialName.isNotEmpty) name = _unescapeHtml(specialName);
        desc = _unescapeHtml(data['intro']?.toString() ?? '');
        cover = _kgCover(data['imgurl']);
      }
    } catch (_) {
      // 歌单名拉不到不挡导入，歌曲已到手
    }
    return (name: name, desc: desc, cover: cover, songs: songs);
  }

  /// 平台歌词兜底：音源 lyric action 拿不到时直连平台歌词接口。
  /// 失败/无歌词返回 null，不挡播放。
  static Future<LxLyric?> fetchPlatformLyric(LxMusicInfo info) async {
    try {
      return switch (info.source) {
        LxPlatform.kw => await _kwLyric(info.songmid),
        LxPlatform.tx => await _txLyric(info.songmid),
        LxPlatform.wy => await _wyLyric(info.songmid),
        LxPlatform.kg => await _kgLyric(info),
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  /// 按歌名+歌手搜平台拿歌词兜底（xu 2026-12-15「歌词
  /// 一直加载不出来」定罪修复）：
  /// ①旧实现四平台串行、每步 15s 超时，最坏挂一分钟；
  /// ②关键词带歌手时酷我搜索回垃圾结果（实测「无期 音乐
  /// 怪人」首条青衣），只搜歌名反而对版；
  /// ③只试最像一首：网易云「无期-音乐怪人」本身无歌词
  /// （实测 lyric 空），同名其他版本有词却不试；
  /// ④酷狗轨没有平台歌词分支。
  /// 现：四平台并行、只搜歌名、按相关度排候选逐个试到
  /// 有词为止（每平台最多 3 首），单步 6s 超时。
  static Future<LxLyric?> fetchLyricByTitleArtist(
      String title, String artist) async {
    final t = title.trim();
    if (t.isEmpty) return null;
    final results = await Future.wait([
      for (final platform in [
        LxPlatform.kw,
        LxPlatform.wy,
        LxPlatform.kg,
        LxPlatform.tx,
      ])
        _lyricFromPlatformSearch(platform, t, artist.trim()),
    ]);
    for (final lyric in results) {
      if (lyric != null && !lyric.isEmpty) return lyric;
    }
    return null;
  }

  static Future<LxLyric?> _lyricFromPlatformSearch(
      String platform, String title, String artist) async {
    try {
      final hits = await LxSearchService.search(platform, title)
          .timeout(const Duration(seconds: 6));
      final ranked = _rankLyricHits(hits, title, artist);
      for (final hit in ranked.take(3)) {
        final lyric = await fetchPlatformLyric(hit)
            .timeout(const Duration(seconds: 6));
        if (lyric != null && !lyric.isEmpty) return lyric;
      }
    } catch (_) {}
    return null;
  }

  static String _normName(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-_/·・.,，。:：;；()（）\[\]【】]'), '');

  /// 候选排序：歌名歌手都对版 > 歌名对版 > 歌名包含；
  /// 歌名完全对不上的一律不要（不拿错歌词糊弄）
  static List<LxMusicInfo> _rankLyricHits(
      List<LxMusicInfo> hits, String title, String artist) {
    final nt = _normName(title);
    final na = _normName(artist);
    final scored = <(int, LxMusicInfo)>[];
    for (final h in hits) {
      final hn = _normName(h.name);
      var score = 0;
      if (hn == nt) {
        score += 4;
      } else if (hn.contains(nt) || nt.contains(hn)) {
        score += 2;
      } else {
        continue;
      }
      if (na.isNotEmpty) {
        final hs = _normName(h.singer);
        if (hs == na) {
          score += 3;
        } else if (hs.contains(na) || na.contains(hs)) {
          score += 1;
        }
      }
      scored.add((score, h));
    }
    scored.sort((a, b) => b.$1.compareTo(a.$1));
    return [for (final e in scored) e.$2];
  }

  /// 酷狗歌词（2026-12-15 curl 实测通）：lyrics.kugou.com
  /// 按 hash 搜候选 → download 取 lrc（content 为 base64）
  static Future<LxLyric?> _kgLyric(LxMusicInfo info) async {
    final hash = (info.raw['hash']?.toString() ?? '').isNotEmpty
        ? info.raw['hash'].toString()
        : info.songmid;
    if (hash.isEmpty) return null;
    final searchJson = JsonUtils.parseMap(await _getText(
      'http://lyrics.kugou.com/search?ver=1&man=yes&client=mobi'
      '&keyword=&duration=&hash=$hash',
    ));
    final candidates = searchJson?['candidates'];
    if (candidates is! List || candidates.isEmpty) return null;
    final first = candidates.first;
    if (first is! Map) return null;
    final id = first['id']?.toString() ?? '';
    final accesskey = first['accesskey']?.toString() ?? '';
    if (id.isEmpty || accesskey.isEmpty) return null;
    final dlJson = JsonUtils.parseMap(await _getText(
      'http://lyrics.kugou.com/download?ver=1&client=pc'
      '&id=$id&accesskey=$accesskey&fmt=lrc&charset=utf8',
    ));
    final lyric = _decodeBase64(dlJson?['content']?.toString() ?? '');
    return lyric.trim().isEmpty ? null : LxLyric(lyric: lyric);
  }

  // ===== 酷我 kw =====
  // 榜单目录无公开列表端点，LX 本体亦是写死 bang id 目录；
  // 以下 id 均实测有榜（2026-12-14）。封面/歌数在详情里，
  // 目录先给名字，点开拉详情时歌曲自带封面。

  static const _kwBangCatalog = <(String, String)>[
    ('93', '酷我飙升榜'),
    ('16', '酷我热歌榜'),
    ('17', '酷我新歌榜'),
    ('158', '短视频热歌榜'),
    ('284', '酷我热评榜'),
    ('104', '酷我先锋榜'),
    ('145', '酷我畅销榜'),
    ('26', '酷我经典榜'),
  ];

  /// 酷我排行榜带真封面（0.0.35：原目录无 cover 初显灰，
  /// 切歌单才有图）：并行拉各榜详情头 v9_pic2 榜单图，
  /// 单榜失败回空走渐变封面卡，不挡列表。
  static Future<List<LxPlaylistRef>> _kwCharts() async {
    final covers = await Future.wait([
      for (final (id, _) in _kwBangCatalog) _kwBangCover(id),
    ]);
    return [
      for (var i = 0; i < _kwBangCatalog.length; i++)
        LxPlaylistRef(
          platform: LxPlatform.kw,
          id: _kwBangCatalog[i].$1,
          name: _kwBangCatalog[i].$2,
          cover: covers[i],
          isChart: true,
        ),
    ];
  }

  static Future<String> _kwBangCover(String bangId) async {
    try {
      final url = 'http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json'
          '&pn=0&rn=1&type=bang&data=content&id=$bangId'
          '&show_copyright_off=0&pcmp4=1&isbang=1';
      final json = JsonUtils.parseMap(
          await _getText(url).timeout(const Duration(seconds: 8)));
      final pic = json?['v9_pic2']?.toString() ?? '';
      if (pic.isNotEmpty) return pic;
      final list = json?['musiclist'];
      if (list is List && list.isNotEmpty && list.first is Map) {
        return (list.first as Map)['albumpic']?.toString() ?? '';
      }
    } catch (_) {}
    return '';
  }

  static Future<List<LxMusicInfo>> _kwBangSongs(String bangId) async {
    final url = 'http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json'
        '&pn=0&rn=$_songLimit&type=bang&data=content&id=$bangId'
        '&show_copyright_off=0&pcmp4=1&isbang=1';
    final json = JsonUtils.parseMap(await _getText(url));
    final list = json?['musiclist'];
    if (list is! List) throw const LxException('榜单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _kwBangSong(item),
    ];
  }

  static LxMusicInfo _kwBangSong(Map item) {
    final duration = _intOf(item['duration']);
    return LxMusicInfo(
      source: LxPlatform.kw,
      songmid: item['id'].toString(),
      name: _unescapeHtml(item['name']?.toString() ?? ''),
      singer: _unescapeHtml(item['artist']?.toString() ?? ''),
      albumName: _unescapeHtml(item['album']?.toString() ?? ''),
      albumId: item['albumid']?.toString() ?? '',
      interval: _interval(duration),
      durationSec: duration,
      qualitys: _kwFormatsQualitys(item['formats']?.toString() ?? ''),
      raw: {'hash': item['id'].toString()},
    );
  }

  /// formats 形如 AAC48|ALFLAC|MP3128|MP3H|OGG192 —— 归一音质档
  static List<String> _kwFormatsQualitys(String formats) {
    final found = <String>{'128k'};
    if (formats.contains('MP3H')) found.add('320k');
    if (formats.contains('ALFLAC')) found.add('flac');
    return _sortQualitys(found);
  }

  static Future<List<LxPlaylistRef>> _kwPlaylists() async {
    const url = 'http://wapi.kuwo.cn/api/pc/classify/playlist/'
        'getRcmPlayList?loginUid=0&loginSid=0&appUid=76039576'
        '&pn=1&rn=30&order=hot';
    final json = JsonUtils.parseMap(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['data'] : null;
    if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty)
          LxPlaylistRef(
            platform: LxPlatform.kw,
            id: item['id'].toString(),
            name: _unescapeHtml(item['name']?.toString() ?? ''),
            cover: item['img']?.toString() ?? '',
            desc: _unescapeHtml(item['uname']?.toString() ?? ''),
            playCount: _intOf(item['listencnt']),
            trackCount: _intOf(item['total']),
          ),
    ];
  }

  static Future<List<LxMusicInfo>> _kwPlaylistSongs(String pid) async {
    final url = 'http://nplserver.kuwo.cn/pl.svc?op=getlistinfo'
        '&pid=$pid&pn=0&rn=1000&encode=utf8&keyset=pl2012'
        '&identity=kuwo&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1';
    final json = JsonUtils.parseMap(await _getText(url));
    final list = json?['musiclist'];
    if (list is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _kwPlaylistSong(item),
    ];
  }

  static LxMusicInfo _kwPlaylistSong(Map item) {
    final duration = _intOf(item['duration']);
    return LxMusicInfo(
      source: LxPlatform.kw,
      songmid: item['id'].toString(),
      name: _unescapeHtml(item['name']?.toString() ?? ''),
      singer: _unescapeHtml(item['artist']?.toString() ?? ''),
      albumName: _unescapeHtml(item['album']?.toString() ?? ''),
      albumId: item['albumid']?.toString() ?? '',
      interval: _interval(duration),
      durationSec: duration,
      img: item['albumpic']?.toString() ?? '',
      qualitys: _kwMinfoQualitys(item['N_MINFO']?.toString() ?? ''),
      raw: {'hash': item['id'].toString()},
    );
  }

  /// N_MINFO 同搜索侧口径（level/bitrate/format 串）
  static List<String> _kwMinfoQualitys(String nMinfo) {
    final found = <String>{};
    for (final seg in nMinfo.split(';')) {
      final bitrate = RegExp(r'bitrate:(\d+)').firstMatch(seg)?.group(1);
      final format =
          RegExp(r'format:(\w+)').firstMatch(seg)?.group(1)?.toLowerCase();
      if (format == 'flac') {
        found.add(bitrate == '4000' ? 'flac24bit' : 'flac');
      } else if (bitrate == '320') {
        found.add('320k');
      } else if (bitrate == '192') {
        found.add('192k');
      } else if (bitrate == '128') {
        found.add('128k');
      }
    }
    // 格式未探明返回空（未知≠只有128k）：空表时按用户
    // 所选音质直传音源，不锁死 128k（审计小项）
    return _sortQualitys(found);
  }

  static Future<LxLyric?> _kwLyric(String musicId) async {
    final url =
        'http://m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=$musicId';
    final json = JsonUtils.parseMap(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['lrclist'] : null;
    if (list is! List || list.isEmpty) return null;
    final buf = StringBuffer();
    for (final line in list.whereType<Map>()) {
      final time = double.tryParse(line['time']?.toString() ?? '') ?? -1;
      final text = line['lineLyric']?.toString() ?? '';
      if (time < 0 || text.isEmpty) continue;
      final m = time ~/ 60;
      final s = time - m * 60;
      buf.writeln('[${m.toString().padLeft(2, '0')}:'
          '${s.toStringAsFixed(2).padLeft(5, '0')}]$text');
    }
    final lyric = buf.toString().trim();
    return lyric.isEmpty ? null : LxLyric(lyric: lyric);
  }

  // ===== QQ tx =====

  static const _txHeaders = {'referer': 'https://y.qq.com/'};

  static Future<List<LxPlaylistRef>> _txCharts() async {
    const url = 'https://c.y.qq.com/v8/fcg-bin/fcg_myqq_toplist.fcg'
        '?format=json&inCharset=utf8&outCharset=utf-8';
    final json = JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
    final data = json?['data'];
    final list = data is Map ? data['topList'] : null;
    if (list is! List) throw const LxException('排行榜加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        LxPlaylistRef(
          platform: LxPlatform.tx,
          id: item['id'].toString(),
          name: item['topTitle']?.toString() ?? '',
          cover: item['picUrl']?.toString() ?? '',
          playCount: _intOf(item['listenCount']),
          isChart: true,
          preview: [
            for (final s in (item['songList'] is List
                ? (item['songList'] as List).whereType<Map>()
                : const <Map>[]))
              '${s['songname'] ?? ''} - ${s['singername'] ?? ''}',
          ],
        ),
    ];
  }

  static Future<List<LxMusicInfo>> _txTopSongs(String topId) async {
    final url = 'https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg'
        '?tpl=3&page=detail&date=&topid=$topId&type=top'
        '&song_begin=0&song_num=$_songLimit&g_tk=5381&loginUin=0&hostUin=0'
        '&format=json&inCharset=utf8&outCharset=utf-8&notice=0'
        '&platform=yqq.json&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
    final list = json?['songlist'];
    if (list is! List) throw const LxException('榜单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if (item['data'] is Map) _txOldSong(item['data'] as Map),
    ].where((e) => e.songmid.isNotEmpty).toList();
  }

  static Future<List<LxPlaylistRef>> _txPlaylists(String category) async {
    final categoryId = await _txCategoryId(category);
    final url = 'https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg'
        '?picmid=1&g_tk=5381&loginUin=0&hostUin=0&format=json'
        '&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json'
        '&needNewCode=0&categoryId=$categoryId&sortId=5&sin=0&ein=29';
    final json = JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
    final data = json?['data'];
    final list = data is Map ? data['list'] : null;
    if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['dissid']?.toString() ?? '').isNotEmpty)
          LxPlaylistRef(
            platform: LxPlatform.tx,
            id: item['dissid'].toString(),
            name: _unescapeHtml(item['dissname']?.toString() ?? ''),
            cover: item['imgurl']?.toString() ?? '',
            desc: item['creator'] is Map
                ? (item['creator'] as Map)['name']?.toString() ?? ''
                : '',
            playCount: _intOf(item['listennum']),
          ),
    ];
  }

  /// QQ 分类名 → categoryId（查 fcg_get_diss_tag_conf 全表匹配，
  /// 找不到/热门回落全部 10000000）
  static Future<int> _txCategoryId(String category) async {
    if (category.isEmpty || category == '热门') return 10000000;
    try {
      const url = 'https://c.y.qq.com/splcloud/fcgi-bin/'
          'fcg_get_diss_tag_conf.fcg?format=json&inCharset=utf8'
          '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0';
      final json =
          JsonUtils.parseMap(await _getText(url, headers: _txHeaders));
      final data = json?['data'];
      final groups = data is Map ? data['categories'] : null;
      if (groups is List) {
        for (final group in groups.whereType<Map>()) {
          final items = group['items'];
          if (items is! List) continue;
          for (final item in items.whereType<Map>()) {
            if (item['categoryName']?.toString() == category) {
              return _intOf(item['categoryId']);
            }
          }
        }
      }
    } catch (_) {
      // 分类表拉不到就回落全部，不挡歌单
    }
    return 10000000;
  }

  static Future<List<LxMusicInfo>> _txDissSongs(String dissId) async {
    final url = 'https://c.y.qq.com/qzone/fcg-bin/'
        'fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0'
        '&disstid=$dissId&format=json&g_tk=5381&loginUin=0&hostUin=0'
        '&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json'
        '&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://y.qq.com/n/yqq/playlist',
    }));
    final cdlist = json?['cdlist'];
    final first =
        cdlist is List && cdlist.isNotEmpty ? cdlist.first : null;
    final list = first is Map ? first['songlist'] : null;
    if (list is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>()) _txOldSong(item),
    ].where((e) => e.songmid.isNotEmpty).toList();
  }

  /// QQ 旧版 songlist 单曲形态（榜单详情/歌单详情同构）：
  /// songmid/songid/songname/singer/albumname/albummid/interval/
  /// strMediaMid/size128/size320/sizeflac。
  static LxMusicInfo _txOldSong(Map item) {
    final mid = item['songmid']?.toString() ?? '';
    final singers = item['singer'];
    final singer = singers is List
        ? singers
            .whereType<Map>()
            .map((s) => s['name']?.toString() ?? '')
            .where((s) => s.isNotEmpty)
            .join('、')
        : '';
    final albumMid = item['albummid']?.toString() ?? '';
    final duration = _intOf(item['interval']);
    final found = <String>{'128k'};
    if (_intOf(item['size320']) > 0) found.add('320k');
    if (_intOf(item['sizeflac']) > 0) found.add('flac');
    return LxMusicInfo(
      source: LxPlatform.tx,
      songmid: mid,
      name: _unescapeHtml(item['songname']?.toString() ?? ''),
      singer: _unescapeHtml(singer),
      albumName: _unescapeHtml(item['albumname']?.toString() ?? ''),
      albumId: item['albumid']?.toString() ?? '',
      albumMid: albumMid,
      interval: _interval(duration),
      durationSec: duration,
      img: albumMid.isEmpty
          ? ''
          : 'https://y.gtimg.cn/music/photo_new/'
              'T002R500x500M000$albumMid.jpg',
      qualitys: _sortQualitys(found),
      raw: {
        'songId': item['songid'],
        'strMediaMid': item['strMediaMid']?.toString() ?? mid,
        'albumMid': albumMid,
      },
    );
  }

  static Future<LxLyric?> _txLyric(String songmid) async {
    final url = 'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg'
        '?songmid=$songmid&g_tk=5381&format=json&inCharset=utf8'
        '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://y.qq.com/portal/player.html',
    }));
    final lyric = _decodeBase64(json?['lyric']?.toString() ?? '');
    if (lyric.trim().isEmpty) return null;
    final trans = _decodeBase64(json?['trans']?.toString() ?? '');
    return LxLyric(lyric: lyric, tlyric: trans.isEmpty ? null : trans);
  }

  static String _decodeBase64(String s) {
    if (s.isEmpty) return '';
    try {
      return utf8.decode(base64.decode(s), allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  // ===== 网易云 wy =====

  static const _wyHeaders = {'referer': 'https://music.163.com/'};

  static Future<List<LxPlaylistRef>> _wyCharts() async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/toplist/detail',
      headers: _wyHeaders,
    ));
    final list = json?['list'];
    if (list is! List) throw const LxException('排行榜加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        LxPlaylistRef(
          platform: LxPlatform.wy,
          id: item['id'].toString(),
          name: item['name']?.toString() ?? '',
          cover: item['coverImgUrl']?.toString() ?? '',
          desc: item['updateFrequency']?.toString() ?? '',
          playCount: _intOf(item['playCount']),
          trackCount: _intOf(item['trackCount']),
          isChart: true,
        ),
    ];
  }

  static Future<List<LxPlaylistRef>> _wyPlaylists(String category) async {
    if (category.isNotEmpty && category != '热门') {
      final json = JsonUtils.parseMap(await _getText(
        'https://music.163.com/api/playlist/list'
        '?cat=${Uri.encodeComponent(category)}&order=hot&limit=30&offset=0',
        headers: _wyHeaders,
      ));
      final list = json?['playlists'];
      if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
      return [
        for (final item in list.whereType<Map>())
          LxPlaylistRef(
            platform: LxPlatform.wy,
            id: item['id'].toString(),
            name: item['name']?.toString() ?? '',
            cover: item['coverImgUrl']?.toString() ?? '',
            playCount: _intOf(item['playCount']),
            trackCount: _intOf(item['trackCount']),
          ),
      ];
    }
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/personalized/playlist?limit=30',
      headers: _wyHeaders,
    ));
    final list = json?['result'];
    if (list is! List) throw const LxException('推荐歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        LxPlaylistRef(
          platform: LxPlatform.wy,
          id: item['id'].toString(),
          name: item['name']?.toString() ?? '',
          cover: item['picUrl']?.toString() ?? '',
          desc: item['copywriter']?.toString() ?? '',
          playCount: _intOf(item['playCount']),
          trackCount: _intOf(item['trackCount']),
        ),
    ];
  }

  static Future<List<LxMusicInfo>> _wyPlaylistSongs(String id) async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/v6/playlist/detail?id=$id&n=1000',
      headers: _wyHeaders,
    ));
    final playlist = json?['playlist'];
    final tracks = playlist is Map ? playlist['tracks'] : null;
    if (tracks is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in tracks.whereType<Map>())
        if ((item['id']?.toString() ?? '').isNotEmpty) _wySong(item),
    ];
  }

  static LxMusicInfo _wySong(Map item) {
    final ar = item['ar'];
    final singer = ar is List
        ? ar
            .whereType<Map>()
            .map((a) => a['name']?.toString() ?? '')
            .where((s) => s.isNotEmpty)
            .join('、')
        : '';
    final al = item['al'];
    final durationMs = _intOf(item['dt']);
    final found = <String>{'128k'};
    if (item['m'] != null) found.add('192k');
    if (item['h'] != null) found.add('320k');
    if (item['sq'] != null) found.add('flac');
    if (item['hr'] != null) found.add('flac24bit');
    return LxMusicInfo(
      source: LxPlatform.wy,
      songmid: item['id'].toString(),
      name: item['name']?.toString() ?? '',
      singer: singer,
      albumName: al is Map ? al['name']?.toString() ?? '' : '',
      albumId: al is Map ? al['id']?.toString() ?? '' : '',
      interval: _interval(durationMs ~/ 1000),
      durationSec: durationMs ~/ 1000,
      img: al is Map ? al['picUrl']?.toString() ?? '' : '',
      qualitys: _sortQualitys(found),
    );
  }

  static Future<LxLyric?> _wyLyric(String id) async {
    final json = JsonUtils.parseMap(await _getText(
      'https://music.163.com/api/song/lyric?id=$id&lv=1&kv=1&tv=-1',
      headers: _wyHeaders,
    ));
    final lrc = json?['lrc'];
    final lyric = lrc is Map ? lrc['lyric']?.toString() ?? '' : '';
    if (lyric.trim().isEmpty) return null;
    final tlyric = json?['tlyric'];
    final trans =
        tlyric is Map ? tlyric['lyric']?.toString() ?? '' : '';
    return LxLyric(lyric: lyric, tlyric: trans.isEmpty ? null : trans);
  }


  // ===== 酷狗 kg =====
  // 榜单/榜单歌曲/搜索端点 2026-12-14 curl 实测有数据；
  // 歌单列表端点（tag/playlist、special/list）实测 Access Deny，
  // 歌单分区走既有降级重试，不造假数据。响应带
  // <!--KG_TAG_RES_START--> 注释包裹，解析前剥掉。

  static Map<String, dynamic>? _kgJson(String text) {
    final stripped = text.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');
    return JsonUtils.parseMap(stripped);
  }

  static String _kgCover(Object? url) =>
      (url?.toString() ?? '').replaceAll('{size}', '400');

  static Future<List<LxPlaylistRef>> _kgCharts() async {
    const url = 'http://mobilecdnbj.kugou.com/api/v3/rank/list'
        '?version=9108&plat=0&showtype=2&parentid=0&apiver=6'
        '&area_code=1&withsong=1&with_res_tag=1';
    final json = _kgJson(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['info'] : null;
    if (list is! List) throw const LxException('排行榜加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['rankid']?.toString() ?? '').isNotEmpty)
          LxPlaylistRef(
            platform: LxPlatform.kg,
            id: item['rankid'].toString(),
            name: item['rankname']?.toString() ?? '',
            cover: _kgCover(item['album_img_9'] ?? item['imgurl']),
            playCount: _intOf(item['play_times']),
            isChart: true,
          ),
    ];
  }

  static Future<List<LxPlaylistRef>> _kgPlaylists() async {
    const url = 'http://mobilecdnbj.kugou.com/api/v3/tag/playlist'
        '?apiver=2&tagid=0&pagesize=30&plat=0&area_code=1&version=9108';
    final json = _kgJson(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['info'] : null;
    if (list is! List) throw const LxException('酷狗歌单暂时加载不了');
    return [
      for (final item in list.whereType<Map>())
        if ((item['specialid']?.toString() ?? '').isNotEmpty)
          LxPlaylistRef(
            platform: LxPlatform.kg,
            id: item['specialid'].toString(),
            name: item['specialname']?.toString() ?? '',
            cover: _kgCover(item['imgurl']),
            desc: item['username']?.toString() ?? '',
            playCount: _intOf(item['play_count']),
            trackCount: _intOf(item['songcount']),
          ),
    ];
  }

  static Future<List<LxMusicInfo>> _kgRankSongs(String rankId) async {
    final url = 'http://mobilecdnbj.kugou.com/api/v3/rank/song'
        '?version=9108&ranktype=1&plat=0&pagesize=$_songLimit'
        '&area_code=1&page=1&rankid=$rankId&with_res_tag=1';
    final json = _kgJson(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['info'] : null;
    if (list is! List) throw const LxException('榜单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['hash']?.toString() ?? '').isNotEmpty) _kgSong(item),
    ];
  }

  static Future<List<LxMusicInfo>> _kgPlaylistSongs(String specialId) async {
    final url = 'http://mobilecdnbj.kugou.com/api/v3/special/song'
        '?version=9108&specialid=$specialId&need_sort=1&plat=0'
        '&pagesize=-1&area_code=1&page=1&with_res_tag=1';
    final json = _kgJson(await _getText(url));
    final data = json?['data'];
    final list = data is Map ? data['info'] : null;
    if (list is! List) throw const LxException('歌单加载失败，请重试');
    return [
      for (final item in list.whereType<Map>())
        if ((item['hash']?.toString() ?? '').isNotEmpty) _kgSong(item),
    ];
  }

  /// 酷狗单曲归一（榜单/歌单/搜索同构，搜索侧复用字段口径）：
  /// songmid 用 hash，raw 带各档 hash 供音源解析。
  static LxMusicInfo _kgSong(Map item) {
    final authors = item['authors'];
    var singer = item['singername']?.toString() ?? '';
    if (singer.isEmpty && authors is List) {
      singer = authors
          .whereType<Map>()
          .map((a) => a['author_name']?.toString() ?? '')
          .where((e) => e.isNotEmpty)
          .join('、');
    }
    final trans = item['trans_param'];
    final cover = trans is Map ? _kgCover(trans['union_cover']) : '';
    final duration = _intOf(item['duration']);
    final found = <String>{'128k'};
    if (_intOf(item['320filesize']) > 0) found.add('320k');
    if (_intOf(item['sqfilesize']) > 0) found.add('flac');
    return LxMusicInfo(
      source: LxPlatform.kg,
      songmid: item['hash'].toString(),
      name: _unescapeHtml(item['songname']?.toString() ?? ''),
      singer: _unescapeHtml(singer),
      albumName: _unescapeHtml(item['album_name']?.toString() ?? ''),
      albumId: item['album_id']?.toString() ?? '',
      interval: _interval(duration),
      durationSec: duration,
      img: cover,
      qualitys: _sortQualitys(found),
      raw: {
        'hash': item['hash'].toString(),
        '320hash': item['320hash']?.toString() ?? '',
        'sqhash': item['sqhash']?.toString() ?? '',
        'albumId': item['album_id']?.toString() ?? '',
      },
    );
  }

  static const _qualityOrder = [
    '128k', '192k', '320k', 'flac', 'flac24bit', 'hires', 'master',
  ];

  static List<String> _sortQualitys(Set<String> found) {
    final list = found.toList()
      ..sort((a, b) {
        final ia = _qualityOrder.indexOf(a);
        final ib = _qualityOrder.indexOf(b);
        return (ia < 0 ? 99 : ia).compareTo(ib < 0 ? 99 : ib);
      });
    return list;
  }
}
