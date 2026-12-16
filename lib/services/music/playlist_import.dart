import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/utils/json_utils.dart';

/// 本地歌单文件导入解析 + 导出格式（Pro 0.0.10）。
///
/// 导出（.json/.cmpl/.cpl 同内容）：本应用格式
/// `{app, type: playlist, name, description, songs: [LxMusicInfo]}`，
/// 导入回来字段全量、点播经洛雪音源重新解析。
///
/// 导入兼容常见歌单 JSON 形态：
/// - 本应用导出格式（上）；
/// - `{name/title, description/desc, songs/list/tracks: [...]}`；
/// - 洛雪 LX Music 歌单导出 `{name, list: [musicInfo...]}` 与
///   备份形态 `{playList: [{name, list: [...]}]}`（多歌单全导）；
/// - 裸歌曲数组 `[...]`（歌单名回落文件名）；
/// - 单曲字段别名：name/title、singer/artist、source/platform、
///   songmid/id/mid/hash、albumName/album、img/cover/pic、
///   interval/duration、qualitys 或 types[{type}]。
/// 无平台键或无歌曲 id 的条目跳过并计数（本地文件轨无法跨机
/// 解析，不造假）。
class ImportedPlaylist {
  const ImportedPlaylist({
    required this.name,
    this.description = '',
    required this.songs,
  });

  final String name;
  final String description;
  final List<LxMusicInfo> songs;
}

/// 解析结果：歌单列表 + 跳过条数（无平台/id 的歌曲）
class PlaylistImportResult {
  const PlaylistImportResult(this.playlists, this.skipped);

  final List<ImportedPlaylist> playlists;
  final int skipped;
}

abstract final class PlaylistImport {
  /// 导出单个歌单为 JSON 文本（分享/存文件，导入可往返）
  static String exportJson({
    required String name,
    required String description,
    required List<LxMusicInfo> songs,
  }) =>
      JsonUtils.encode({
        'app': 'cmplayer-pro',
        'type': 'playlist',
        'version': 1,
        'name': name,
        'description': description,
        'songs': songs.map((s) => s.toJson()).toList(),
      });

  /// 解析歌单文件文本。[fallbackName] 裸数组/无名歌单时用文件名。
  /// 解析不出任何歌单抛 [FormatException]（中文说明）。
  static PlaylistImportResult parse(String text, {String fallbackName = ''}) {
    final parsed = JsonUtils.parse(text);
    if (parsed == null) {
      throw const FormatException('文件不是有效的 JSON 歌单');
    }
    var skipped = 0;
    final playlists = <ImportedPlaylist>[];

    void addOne(Map<dynamic, dynamic> map, {String nameHint = ''}) {
      final rawSongs = _songListOf(map);
      if (rawSongs == null) return;
      final songs = <LxMusicInfo>[];
      for (final item in rawSongs.whereType<Map>()) {
        final info = _songOf(item);
        if (info == null) {
          skipped++;
        } else {
          songs.add(info);
        }
      }
      final name = _str(map, ['name', 'title']);
      playlists.add(ImportedPlaylist(
        name: name.isNotEmpty
            ? name
            : (nameHint.isNotEmpty ? nameHint : '导入的歌单'),
        description: _str(map, ['description', 'desc']),
        songs: songs,
      ));
    }

    if (parsed is List) {
      // 裸数组：歌曲数组，或歌单数组（元素带 songs/list）
      final looksLikePlaylists = parsed.whereType<Map>().any(
            (m) => _songListOf(m) != null && _songOf(m) == null,
          );
      if (looksLikePlaylists) {
        for (final item in parsed.whereType<Map>()) {
          addOne(item, nameHint: fallbackName);
        }
      } else {
        addOne(
          {'name': fallbackName, 'songs': parsed},
          nameHint: fallbackName,
        );
      }
    } else if (parsed is Map) {
      // 备份形态：{playList/playlists: [歌单...]}
      final nested = parsed['playList'] ?? parsed['playlists'];
      if (nested is List && _songListOf(parsed) == null) {
        for (final item in nested.whereType<Map>()) {
          addOne(item, nameHint: fallbackName);
        }
      } else {
        addOne(parsed, nameHint: fallbackName);
      }
    }
    if (playlists.isEmpty) {
      throw const FormatException('没认出歌单内容，请确认是歌单 JSON 文件');
    }
    return PlaylistImportResult(playlists, skipped);
  }

  static List<dynamic>? _songListOf(Map<dynamic, dynamic> map) {
    for (final key in const ['songs', 'list', 'tracks', 'musicList']) {
      final v = map[key];
      if (v is List) return v;
    }
    return null;
  }

  static String _str(Map<dynamic, dynamic> map, List<String> keys) {
    for (final k in keys) {
      final v = map[k]?.toString().trim() ?? '';
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  /// 单曲归一：平台键归一到 LX 键（kw/tx/wy/kg/mg），
  /// 认不出平台或没有歌曲 id 返回 null（跳过计数）。
  static LxMusicInfo? _songOf(Map<dynamic, dynamic> item) {
    final source = _platformOf(_str(item, ['source', 'platform']));
    if (source.isEmpty) return null;
    var songmid = _str(item,
        ['songmid', 'mid', 'id', 'hash', 'songId', 'copyrightId', 'bvid', 'path', 'url']);
    if (songmid.isEmpty) return null;
    // 酷我 rid 形态 MUSIC_12345 → 12345
    if (songmid.startsWith('MUSIC_')) songmid = songmid.substring(6);
    final name = _str(item, ['name', 'title', 'songname']);
    if (name.isEmpty) return null;
    final durationSec = _durationSecOf(item);
    return LxMusicInfo(
      source: source,
      songmid: songmid,
      name: name,
      singer: _singerOf(item),
      albumName: _str(item, ['albumName', 'album']),
      albumId: _str(item, ['albumId']),
      albumMid: _str(item, ['albumMid', 'albummid']),
      interval: _str(item, ['interval']).isNotEmpty
          ? _str(item, ['interval'])
          : _intervalText(durationSec),
      durationSec: durationSec,
      img: _str(item, ['img', 'cover', 'pic', 'picUrl', 'albumImg']),
      qualitys: _qualitysOf(item),
      raw: _rawOf(item, source, songmid),
    );
  }

  static String _platformOf(String raw) {
    final v = raw.trim().toLowerCase();
    final known = switch (v) {
      'kw' || 'kuwo' || '酷我' || '酷我音乐' => LxPlatform.kw,
      'tx' || 'qq' || 'qqmusic' || 'qq音乐' => LxPlatform.tx,
      'wy' || 'netease' || '163' || '网易云' || '网易云音乐' => LxPlatform.wy,
      'kg' || 'kugou' || '酷狗' || '酷狗音乐' => LxPlatform.kg,
      'mg' || 'migu' || '咪咕' || '咪咕音乐' => LxPlatform.mg,
      'qs' || '汽水' || '汽水音乐' => LxPlatform.qs,
      'jo' || 'joox' => LxPlatform.joox,
      'bl' || 'bili' || 'bilibili' || '哔哩哔哩' => LxPlatform.bl,
      'local' || '本地' || '本地音乐' => LxPlatform.local,
      'ytb' || 'youtube' => LxPlatform.ytb,
      'xm' || '喜马拉雅' => LxPlatform.xm,
      _ => '',
    };
    if (known.isNotEmpty) return known;
    // 未知平台键原样保留（审计：歌单导入丢平台——聚合源的
    // sd 等平台歌被整首跳过）：音源声明了就能解析，
    // 没声明时点播如实报错，不在导入时丢歌
    return RegExp(r'^[a-z0-9_]+$').hasMatch(v) ? v : '';
  }

  static String _singerOf(Map<dynamic, dynamic> item) {
    final direct = _str(item, ['singer', 'artist', 'singername']);
    if (direct.isNotEmpty) return direct;
    for (final key in const ['singers', 'artists', 'ar']) {
      final v = item[key];
      if (v is List) {
        final names = v
            .whereType<Map>()
            .map((m) => m['name']?.toString() ?? '')
            .where((e) => e.isNotEmpty)
            .join('、');
        if (names.isNotEmpty) return names;
      }
    }
    return '';
  }

  static int _durationSecOf(Map<dynamic, dynamic> item) {
    final sec = (item['durationSec'] as num?)?.toInt() ?? 0;
    if (sec > 0) return sec;
    final raw = item['duration'];
    if (raw is num) {
      // 毫秒形态（网易云 dt 同类）与秒形态按量级分
      return raw > 3600 ? raw ~/ 1000 : raw.toInt();
    }
    final interval = _str(item, ['interval']);
    final parts = interval.split(':');
    if (parts.length == 2) {
      final m = int.tryParse(parts[0]) ?? 0;
      final s = int.tryParse(parts[1]) ?? 0;
      return m * 60 + s;
    }
    return 0;
  }

  static String _intervalText(int sec) {
    if (sec <= 0) return '';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '${m.toString().padLeft(2, '0')}:'
        '${s.toString().padLeft(2, '0')}';
  }

  static List<String> _qualitysOf(Map<dynamic, dynamic> item) {
    final direct = item['qualitys'];
    if (direct is List && direct.isNotEmpty) {
      return direct.map((e) => e.toString()).toList();
    }
    final types = item['types'];
    if (types is List && types.isNotEmpty) {
      return [
        for (final t in types)
          if (t is Map && (t['type']?.toString() ?? '').isNotEmpty)
            t['type'].toString()
          else if (t is String && t.isNotEmpty)
            t,
      ];
    }
    // 导入歌单音质未探明：空表按所选音质直传，不锁 128k
    return const [];
  }

  /// 音源解析素材：本应用导出 raw 原样保留；外来格式补齐
  /// 平台必需键（酷狗/酷我 hash、QQ strMediaMid）。
  static Map<String, Object?> _rawOf(
    Map<dynamic, dynamic> item,
    String source,
    String songmid,
  ) {
    final raw = item['raw'];
    if (raw is Map && raw.isNotEmpty) {
      return {
        for (final e in raw.entries) e.key.toString(): e.value,
      };
    }
    final out = <String, Object?>{};
    for (final key in const [
      'hash',
      '320hash',
      'sqhash',
      'strMediaMid',
      'songId',
      'albumMid',
    ]) {
      final v = item[key];
      if (v != null && v.toString().isNotEmpty) out[key] = v;
    }
    if (source == LxPlatform.kg || source == LxPlatform.kw) {
      out.putIfAbsent('hash', () => songmid);
    }
    if (source == LxPlatform.tx) {
      out.putIfAbsent('strMediaMid', () => songmid);
    }
    return out;
  }
}
