import 'dart:convert' show utf8;

import 'package:ds_player/http/app_http_client.dart';
import 'package:ds_player/services/music/lx_host.dart' show LxException;
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 平台搜索（LX 协议里搜索不走音源，由宿主直连平台公开搜索接口，
/// 与 LX Music 本体一致）：kw 酷我 / tx QQ / wy 网易云。
/// 结果归一为 [LxMusicInfo]，字段对齐 LX 内部 musicInfo，
/// 之后交给音源 handler 解析 musicUrl/lyric/pic。
///
/// 网络走 AppHttpClient（http 层统一工厂）：T4Request.get 无自定义
/// 头入口，而三平台搜索都挑 UA/Referer。
abstract final class LxSearchService {
  static const pageSize = 30;

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  /// [platform] kw/tx/wy；[page] 从 1 起。
  static Future<List<LxMusicInfo>> search(
    String platform,
    String keyword, {
    int page = 1,
  }) {
    final kw = keyword.trim();
    // 本地平台空词 = 全部本地歌曲（推荐页「全部本地歌曲」卡
    // id=kw: 走这里，旧实现空词直接回空，卡恒空——审计严重项）
    if (kw.isEmpty && platform != LxPlatform.local) {
      return Future.value(const []);
    }
    return switch (platform) {
      LxPlatform.kw => _searchKw(kw, page),
      LxPlatform.tx => _searchTx(kw, page),
      LxPlatform.wy => _searchWy(kw, page),
      LxPlatform.kg => _searchKg(kw, page),
      // 其余全部平台（mg/qs/jo/joox/bl/sd/未知/local，xu
      // 2026-12-16「把所有的都接上」）：先走当前音源 handler
      // 的 search 动作，再走公开端点兜底
      _ => _searchOther(platform, kw, page),
    };
  }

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
        throw LxException('搜索失败（HTTP ${resp.statusCode}）');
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

  // ===== 酷我 kw =====
  // LX Music 本体同款端点：search.kuwo.cn/r.s，pn 从 0 起。
  // abslist[]: MUSICRID=MUSIC_<rid> / NAME / ARTIST / ALBUM /
  // DURATION(秒) / web_albumpic_short / N_MINFO(音质串)。
  static Future<List<LxMusicInfo>> _searchKw(String kw, int page) async {
    final url = 'http://search.kuwo.cn/r.s?client=kt'
        '&all=${Uri.encodeComponent(kw)}&pn=${page - 1}&rn=$pageSize'
        '&uid=794762570&ver=kwplayer_ar_9.2.2.1&vipver=1'
        '&show_copyright_off=1&newver=1&ft=music&cluster=0&strategy=2012'
        '&encoding=utf8&rformat=json&vermerge=1&mobi=1&issubtitle=1';
    final text = await _getText(url);
    final json = JsonUtils.parseMap(text);
    final list = json?['abslist'];
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final rid = (item['MUSICRID']?.toString() ?? '')
          .replaceFirst('MUSIC_', '');
      if (rid.isEmpty) continue;
      final duration = int.tryParse(item['DURATION']?.toString() ?? '') ?? 0;
      final picShort = item['web_albumpic_short']?.toString() ?? '';
      out.add(LxMusicInfo(
        source: LxPlatform.kw,
        songmid: rid,
        name: _unescapeHtml(item['NAME']?.toString() ?? ''),
        singer: _unescapeHtml(item['ARTIST']?.toString() ?? ''),
        albumName: _unescapeHtml(item['ALBUM']?.toString() ?? ''),
        albumId: item['ALBUMID']?.toString() ?? '',
        interval: _interval(duration),
        durationSec: duration,
        img: picShort.isEmpty
            ? ''
            : 'https://img1.kuwo.cn/star/albumcover/500$picShort',
        qualitys: _kwQualitys(item['N_MINFO']?.toString() ?? ''),
        raw: {'hash': rid},
      ));
    }
    return out;
  }

  /// N_MINFO 形如 level:ff,bitrate:2000,format:flac,size:...;
  /// level:p,bitrate:320,... —— 按 bitrate/format 归一音质档。
  static List<String> _kwQualitys(String nMinfo) {
    final found = <String>{};
    for (final seg in nMinfo.split(';')) {
      final bitrate =
          RegExp(r'bitrate:(\d+)').firstMatch(seg)?.group(1);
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

  // ===== QQ tx =====
  // c.y.qq.com client_search_cp（LX 本体同款，须带 Referer）。
  // data.song.list[]: mid / id / name / singer[{name,mid}] /
  // album{mid,name} / interval(秒) / file{media_mid,size_*}。
  static Future<List<LxMusicInfo>> _searchTx(String kw, int page) async {
    final url = 'https://c.y.qq.com/soso/fcgi-bin/client_search_cp'
        '?ct=24&qqmusic_ver=1298&new_json=1&remoteplace=txt.yqq.song'
        '&t=0&aggr=1&cr=1&catZhida=1&lossless=0&flag_qc=0'
        '&p=$page&n=$pageSize&w=${Uri.encodeComponent(kw)}'
        '&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8'
        '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0';
    final text = await _getText(url, headers: const {
      'referer': 'https://y.qq.com/portal/search.html',
    });
    final json = JsonUtils.parseMap(text);
    final data = json?['data'];
    final song = data is Map ? data['song'] : null;
    final list = song is Map ? song['list'] : null;
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final mid = item['mid']?.toString() ?? '';
      if (mid.isEmpty) continue;
      final singers = item['singer'];
      final singer = singers is List
          ? singers
              .whereType<Map>()
              .map((s) => s['name']?.toString() ?? '')
              .where((s) => s.isNotEmpty)
              .join('、')
          : '';
      final album = item['album'];
      final albumMid = album is Map ? album['mid']?.toString() ?? '' : '';
      final file = item['file'];
      final duration = (item['interval'] as num?)?.toInt() ?? 0;
      out.add(LxMusicInfo(
        source: LxPlatform.tx,
        songmid: mid,
        name: _unescapeHtml(
            (item['name'] ?? item['title'])?.toString() ?? ''),
        singer: _unescapeHtml(singer),
        albumName: album is Map
            ? _unescapeHtml(album['name']?.toString() ?? '')
            : '',
        albumId: album is Map ? album['id']?.toString() ?? '' : '',
        albumMid: albumMid,
        interval: _interval(duration),
        durationSec: duration,
        img: albumMid.isEmpty
            ? ''
            : 'https://y.gtimg.cn/music/photo_new/'
                'T002R500x500M000$albumMid.jpg',
        qualitys: _txQualitys(file),
        raw: {
          'songId': item['id'],
          'strMediaMid':
              file is Map ? file['media_mid']?.toString() ?? mid : mid,
          'albumMid': albumMid,
        },
      ));
    }
    return out;
  }

  static List<String> _txQualitys(Object? file) {
    final found = <String>{'128k'};
    if (file is Map) {
      int size(String k) => (file[k] as num?)?.toInt() ?? 0;
      if (size('size_320mp3') > 0) found.add('320k');
      if (size('size_flac') > 0) found.add('flac');
      if (size('size_hires') > 0) found.add('flac24bit');
    }
    return _sortQualitys(found);
  }

  // ===== 网易云 wy =====
  // music.163.com cloudsearch/pc 表单 POST（免 weapi 加密的公开
  // 形态，LX 本体走 weapi；此端点字段同构：result.songs[]:
  // id / name / ar[{name}] / al{name,picUrl} / dt(毫秒) / privilege）。
  static Future<List<LxMusicInfo>> _searchWy(String kw, int page) async {
    final client = AppHttpClient.create();
    try {
      final req = await client
          .postUrl(Uri.parse('https://music.163.com/api/cloudsearch/pc'));
      req.headers.set('user-agent', _ua);
      req.headers.set('referer', 'https://music.163.com/');
      req.headers.set('content-type', 'application/x-www-form-urlencoded');
      final body = 's=${Uri.encodeComponent(kw)}&type=1'
          '&limit=$pageSize&offset=${(page - 1) * pageSize}';
      req.add(utf8.encode(body));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
      }
      if (resp.statusCode != 200) {
        throw LxException('搜索失败（HTTP ${resp.statusCode}）');
      }
      final json =
          JsonUtils.parseMap(utf8.decode(bytes, allowMalformed: true));
      final result = json?['result'];
      final songs = result is Map ? result['songs'] : null;
      if (songs is! List) return const [];
      final out = <LxMusicInfo>[];
      for (final item in songs.whereType<Map>()) {
        final id = item['id']?.toString() ?? '';
        if (id.isEmpty) continue;
        final ar = item['ar'];
        final singer = ar is List
            ? ar
                .whereType<Map>()
                .map((a) => a['name']?.toString() ?? '')
                .where((s) => s.isNotEmpty)
                .join('、')
            : '';
        final al = item['al'];
        final durationMs = (item['dt'] as num?)?.toInt() ?? 0;
        out.add(LxMusicInfo(
          source: LxPlatform.wy,
          songmid: id,
          name: item['name']?.toString() ?? '',
          singer: singer,
          albumName: al is Map ? al['name']?.toString() ?? '' : '',
          albumId: al is Map ? al['id']?.toString() ?? '' : '',
          interval: _interval(durationMs ~/ 1000),
          durationSec: durationMs ~/ 1000,
          img: al is Map ? al['picUrl']?.toString() ?? '' : '',
          qualitys: _wyQualitys(item),
        ));
      }
      return out;
    } finally {
      client.close(force: true);
    }
  }

  /// privilege.maxbr / 歌曲 l|m|h|sq|hr 档位探音质；探不到给全档
  /// （音源侧自会降级，LX 本体亦按 privilege 标 types）。
  static List<String> _wyQualitys(Map item) {
    final found = <String>{'128k'};
    if (item['m'] != null) found.add('192k');
    if (item['h'] != null) found.add('320k');
    if (item['sq'] != null) found.add('flac');
    if (item['hr'] != null) found.add('flac24bit');
    if (found.length == 1) {
      final priv = item['privilege'];
      final maxbr = priv is Map ? (priv['maxbr'] as num?)?.toInt() ?? 0 : 0;
      if (maxbr >= 999000) found.add('flac');
      if (maxbr >= 320000) found.add('320k');
    }
    return _sortQualitys(found);
  }


  // ===== 酷狗 kg =====
  // mobilecdnbj search/song（2026-12-14 实测有数据），响应带
  // <!--KG_TAG_RES_START--> 注释包裹。字段口径与榜单侧一致。
  static Future<List<LxMusicInfo>> _searchKg(String kw, int page) async {
    final url = 'http://mobilecdnbj.kugou.com/api/v3/search/song'
        '?version=9108&keyword=${Uri.encodeComponent(kw)}'
        '&pagesize=$pageSize&plat=0&page=$page&area_code=1'
        '&correct=1&privilege=1&sver=5&tag=em&with_res_tag=1';
    final text = await _getText(url);
    final json = JsonUtils.parseMap(
        text.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), ''));
    final data = json?['data'];
    final list = data is Map ? data['info'] : null;
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final hash = item['hash']?.toString() ?? '';
      if (hash.isEmpty) continue;
      final trans = item['trans_param'];
      final cover = trans is Map
          ? (trans['union_cover']?.toString() ?? '')
              .replaceAll('{size}', '400')
          : '';
      final duration = (item['duration'] as num?)?.toInt() ?? 0;
      final found = <String>{'128k'};
      if (((item['320filesize'] as num?)?.toInt() ?? 0) > 0) {
        found.add('320k');
      }
      if (((item['sqfilesize'] as num?)?.toInt() ?? 0) > 0) {
        found.add('flac');
      }
      out.add(LxMusicInfo(
        source: LxPlatform.kg,
        songmid: hash,
        name: _unescapeHtml(item['songname']?.toString() ?? ''),
        singer: _unescapeHtml(item['singername']?.toString() ?? ''),
        albumName: _unescapeHtml(item['album_name']?.toString() ?? ''),
        albumId: item['album_id']?.toString() ?? '',
        interval: _interval(duration),
        durationSec: duration,
        img: cover,
        qualitys: _sortQualitys(found),
        raw: {
          'hash': hash,
          '320hash': item['320hash']?.toString() ?? '',
          'sqhash': item['sqhash']?.toString() ?? '',
          'albumId': item['album_id']?.toString() ?? '',
        },
      ));
    }
    return out;
  }

  // ===== 其余平台 mg/qs/jo/joox/bl/sd/未知/local =====
  // 顺序：本地曲目过滤（local）→ 音源 search 动作（聚合源
  // 声明了 search 的平台靠它，含 qs/sd 等无公开端点的）→
  // 公开端点（咪咕/JOOX/哔哩 LX 本体同款形态）。全无结果
  // 如实返回空，搜索页显暂无结果，不造假。
  static Future<List<LxMusicInfo>> _searchOther(
      String platform, String kw, int page) async {
    if (platform == LxPlatform.local) return _searchLocal(kw, page);
    try {
      final via = await LxSourceService.to
          .searchViaSource(platform, kw, page)
          .timeout(const Duration(seconds: 25));
      if (via.isNotEmpty) return via;
    } catch (_) {}
    try {
      return switch (platform) {
        LxPlatform.mg => await _searchMg(kw, page),
        LxPlatform.jo || LxPlatform.joox => await _searchJoox(platform, kw, page),
        LxPlatform.bl => await _searchBl(kw, page),
        _ => const <LxMusicInfo>[],
      };
    } catch (_) {
      return const [];
    }
  }

  static List<LxMusicInfo> _searchLocal(String kw, int page) {
    final q = kw.toLowerCase();
    final all = [
      for (final t in LocalMusicService.to.tracks)
        if (q.isEmpty ||
            t.title.toLowerCase().contains(q) ||
            t.artist.toLowerCase().contains(q) ||
            t.url.toLowerCase().contains(q))
          LxMusicInfo(
            source: LxPlatform.local,
            songmid: t.url,
            name: t.title,
            singer: t.artist,
            img: t.cover ?? '',
            durationSec: t.durationMs ~/ 1000,
            interval: _interval(t.durationMs ~/ 1000),
            // 本地文件音质按后缀如实标，不恒 128k
            qualitys: [
              if (t.audioExt == 'flac' || t.audioExt == 'ape') 'flac',
              '320k',
              '128k',
            ],
            raw: {'path': t.url, 'url': t.url},
          ),
    ];
    // 分页切片：旧实现忽略 page 每页回全量，加载更多整表重复
    final start = (page - 1) * pageSize;
    if (start >= all.length) return const [];
    final end = start + pageSize;
    return all.sublist(start, end > all.length ? all.length : end);
  }

  // 咪咕 mg：LX 本体同款 scr_search_tag，musics[] 字段
  // songName/singerName/albumName/copyrightId/picM/时长。
  // VM 出口连不上该域未实测（2026-12-16 curl HTTP 000），
  // 形态照 LX 本体，音源 search 动作排在它前面。
  static Future<List<LxMusicInfo>> _searchMg(String kw, int page) async {
    final url = 'https://m.music.migu.cn/migu/remoting/scr_search_tag'
        '?rows=$pageSize&type=2&keyword=${Uri.encodeComponent(kw)}'
        '&pgc=$page';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://m.music.migu.cn/',
    }));
    final list = json?['musics'];
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final id = (item['copyrightId'] ?? item['songId'] ?? '').toString();
      if (id.isEmpty) continue;
      out.add(LxMusicInfo(
        source: LxPlatform.mg,
        songmid: id,
        name: _unescapeHtml((item['songName'] ?? '').toString()),
        singer: _unescapeHtml((item['singerName'] ?? '').toString()),
        albumName: _unescapeHtml((item['albumName'] ?? '').toString()),
        img: (item['picM'] ?? item['picS'] ?? '').toString(),
        qualitys: const ['128k', '320k', 'flac'],
        raw: {
          'copyrightId': id,
          'songId': (item['songId'] ?? '').toString(),
          'hash': id,
        },
      ));
    }
    return out;
  }

  // JOOX jo/joox：openjoox search/track，tracks[] 字段
  // id/name/artist_list/album/image。VM 出口未通未实测。
  static Future<List<LxMusicInfo>> _searchJoox(
      String platform, String kw, int page) async {
    final url = 'https://api-jooxtt.sanook.com/openjoox/v3/search/track'
        '?country=hk&lang=zh_TW&key=${Uri.encodeComponent(kw)}'
        '&limit=$pageSize&page=${page - 1}';
    final json = JsonUtils.parseMap(await _getText(url));
    final tracks = json?['tracks'] ?? json?['data'];
    final list = tracks is Map ? tracks['items'] ?? tracks['list'] : tracks;
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final id = (item['id'] ?? '').toString();
      if (id.isEmpty) continue;
      final artists = item['artist_list'] ?? item['artists'];
      final singer = artists is List
          ? artists
              .map((e) => e is Map ? (e['name'] ?? '').toString() : '$e')
              .where((e) => e.isNotEmpty)
              .join('、')
          : (item['artist'] ?? '').toString();
      final album = item['album'];
      final dur = int.tryParse('${item['duration'] ?? ''}') ?? 0;
      out.add(LxMusicInfo(
        source: platform,
        songmid: id,
        name: _unescapeHtml((item['name'] ?? '').toString()),
        singer: _unescapeHtml(singer),
        albumName: album is Map
            ? (album['name'] ?? '').toString()
            : (album ?? '').toString(),
        interval: _interval(dur),
        durationSec: dur,
        img: (item['image'] ?? item['cover'] ?? '').toString(),
        qualitys: const ['128k', '320k'],
        raw: {'hash': id},
      ));
    }
    return out;
  }

  // 哔哩哔哩 bl：站内视频搜索（音乐区投稿），bvid 作 songmid，
  // 播放解析走音源 handler。VM 出口未通未实测。
  static Future<List<LxMusicInfo>> _searchBl(String kw, int page) async {
    final url = 'https://api.bilibili.com/x/web-interface/search/type'
        '?search_type=video&keyword=${Uri.encodeComponent(kw)}&page=$page';
    final json = JsonUtils.parseMap(await _getText(url, headers: const {
      'referer': 'https://www.bilibili.com/',
    }));
    final data = json?['data'];
    final list = data is Map ? data['result'] : null;
    if (list is! List) return const [];
    final out = <LxMusicInfo>[];
    for (final item in list.whereType<Map>()) {
      final bvid = (item['bvid'] ?? '').toString();
      if (bvid.isEmpty) continue;
      final pic = (item['pic'] ?? '').toString();
      out.add(LxMusicInfo(
        source: LxPlatform.bl,
        songmid: bvid,
        name: _unescapeHtml(
            (item['title'] ?? '').toString().replaceAll(RegExp(r'<[^>]+>'), '')),
        singer: _unescapeHtml((item['author'] ?? '').toString()),
        interval: (item['duration'] ?? '').toString(),
        img: pic.startsWith('//') ? 'https:$pic' : pic,
        qualitys: const [],
        raw: {'bvid': bvid, 'hash': bvid},
      ));
    }
    return out;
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
