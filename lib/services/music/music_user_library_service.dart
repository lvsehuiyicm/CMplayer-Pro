import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'dart:math' show Random;

import 'package:get/get.dart';

/// 自建歌单一条：歌曲存 LxMusicInfo 全量（含 raw 解析素材），
/// 点播时经洛雪音源重新解析直链，不存易失效的直链。
class UserPlaylist {
  const UserPlaylist({
    required this.id,
    required this.name,
    required this.createdAt,
    this.description = '',
    this.songs = const [],
  });

  final String id;
  final String name;

  /// 歌单描述（可选，0.0.10 新建/编辑弹窗；旧数据无此字段回落空串）
  final String description;
  final DateTime createdAt;
  final List<LxMusicInfo> songs;

  /// 歌单封面：首首有图歌曲的封面
  String get cover {
    for (final s in songs) {
      if (s.img.isNotEmpty) return s.img;
    }
    return '';
  }

  UserPlaylist copyWith({
    String? name,
    String? description,
    List<LxMusicInfo>? songs,
  }) =>
      UserPlaylist(
        id: id,
        name: name ?? this.name,
        description: description ?? this.description,
        createdAt: createdAt,
        songs: songs ?? this.songs,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'description': description,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'songs': songs.map((s) => s.toJson()).toList(),
      };

  static UserPlaylist fromJson(Map<dynamic, dynamic> j) {
    final rawSongs = j['songs'];
    return UserPlaylist(
      id: j['id']?.toString() ?? '',
      name: j['name']?.toString() ?? '',
      description: j['description']?.toString() ?? '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(
          (j['createdAt'] as num?)?.toInt() ?? 0),
      songs: rawSongs is List
          ? rawSongs
              .whereType<Map>()
              .map(LxMusicInfo.fromJson)
              .where((s) => s.songmid.isNotEmpty)
              .toList()
          : const [],
    );
  }
}

/// 播放历史一条：洛雪轨存 [lx]（重播重新解析直链），
/// 本地/收藏等已解析轨存 [track] 轨道 JSON（file 路径/直链原样重播）。
class MusicHistoryEntry {
  const MusicHistoryEntry({
    required this.key,
    required this.title,
    required this.artist,
    required this.playedAt,
    this.cover = '',
    this.lx,
    this.track,
  });

  /// 去重键：洛雪轨 source:songmid，其余轨 url md5
  final String key;
  final String title;
  final String artist;
  final String cover;
  final DateTime playedAt;
  final LxMusicInfo? lx;
  final MusicTrack? track;

  bool get isLx => lx != null;

  Map<String, Object?> toJson() => {
        'key': key,
        'title': title,
        'artist': artist,
        'cover': cover,
        'playedAt': playedAt.millisecondsSinceEpoch,
        'lx': lx?.toJson(),
        'track': track?.toJson(),
      };

  static MusicHistoryEntry fromJson(Map<dynamic, dynamic> j) {
    final rawLx = j['lx'];
    final rawTrack = j['track'];
    return MusicHistoryEntry(
      key: j['key']?.toString() ?? '',
      title: j['title']?.toString() ?? '',
      artist: j['artist']?.toString() ?? '',
      cover: j['cover']?.toString() ?? '',
      playedAt: DateTime.fromMillisecondsSinceEpoch(
          (j['playedAt'] as num?)?.toInt() ?? 0),
      lx: rawLx is Map ? LxMusicInfo.fromJson(rawLx) : null,
      track: rawTrack is Map ? MusicTrack.fromJson(rawTrack) : null,
    );
  }
}

/// 自建歌单 + 播放历史（Pro 音乐）：Pref JSON 持久化
/// （与洛雪音源元数据同口径，不新增 Hive 盒）。
/// 自注册兜底同 LxSourceService：首次取用即 put，页面/控制器可独立工作。
class MusicUserLibraryService extends GetxService {
  static MusicUserLibraryService get to =>
      Get.isRegistered<MusicUserLibraryService>()
          ? Get.find<MusicUserLibraryService>()
          : Get.put(MusicUserLibraryService());

  /// 自建歌单（创建序，Rx 订阅）
  final playlists = RxList<UserPlaylist>();

  /// 播放历史（最近在前，上限 [historyCap]）
  final history = RxList<MusicHistoryEntry>();

  static const historyCap = 100;

  static int _idCounter = 0;

  @override
  void onInit() {
    super.onInit();
    _load();
  }

  void _load() {
    playlists
      ..clear()
      ..addAll(_parseList(Pref.musicUserPlaylists)
          .map(UserPlaylist.fromJson)
          .where((e) => e.id.isNotEmpty))
      ..refresh();
    history
      ..clear()
      ..addAll(_parseList(Pref.musicPlayHistory)
          .map(MusicHistoryEntry.fromJson)
          .where((e) => e.key.isNotEmpty && (e.lx != null || e.track != null)))
      ..refresh();
  }

  List<Map> _parseList(String raw) {
    if (raw.isEmpty) return const [];
    final parsed = JsonUtils.parse(raw);
    if (parsed is! List) return const [];
    return parsed.whereType<Map>().toList();
  }

  void _persistPlaylists() {
    Pref.musicUserPlaylists =
        JsonUtils.encode(playlists.map((e) => e.toJson()).toList());
  }

  void _persistHistory() {
    Pref.musicPlayHistory =
        JsonUtils.encode(history.map((e) => e.toJson()).toList());
  }

  // ===== 自建歌单 =====

  UserPlaylist? playlistById(String id) {
    for (final e in playlists) {
      if (e.id == id) return e;
    }
    return null;
  }

  UserPlaylist createPlaylist(
    String name, {
    String description = '',
    List<LxMusicInfo> songs = const [],
  }) {
    final seen = <String>{};
    // 批量导入同毫秒建多个歌单 id 必撞（审计）：时间+进程
    // 计数+随机后缀，且与存量查重
    String newId;
    do {
      newId = 'pl_${DateTime.now().millisecondsSinceEpoch}'
          '_${_idCounter++}_${Random().nextInt(1 << 30)}';
    } while (playlists.any((e) => e.id == newId));
    final entry = UserPlaylist(
      id: newId,
      name: name.trim().isEmpty ? '未命名歌单' : name.trim(),
      description: description.trim(),
      createdAt: DateTime.now(),
      // 导入去重：同曲只留首条
      songs: [
        for (final s in songs)
          if (seen.add(s.dedupeKey)) s,
      ],
    );
    playlists
      ..add(entry)
      ..refresh();
    _persistPlaylists();
    return entry;
  }

  void renamePlaylist(String id, String name) =>
      updatePlaylist(id, name: name);

  /// 编辑歌单名 + 描述（歌单卡「编辑」/详情页共用）
  void updatePlaylist(String id, {String? name, String? description}) {
    final idx = playlists.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    if (name != null && name.trim().isEmpty) return;
    playlists[idx] = playlists[idx].copyWith(
      name: name?.trim(),
      description: description?.trim(),
    );
    playlists.refresh();
    _persistPlaylists();
  }

  void deletePlaylist(String id) {
    playlists
      ..removeWhere((e) => e.id == id)
      ..refresh();
    _persistPlaylists();
  }

  /// 加入歌单：同曲已在返回 false（不重复加）
  bool addSong(String playlistId, LxMusicInfo info) {
    final idx = playlists.indexWhere((e) => e.id == playlistId);
    if (idx < 0) return false;
    final entry = playlists[idx];
    if (entry.songs.any((s) => s.dedupeKey == info.dedupeKey)) return false;
    playlists[idx] =
        entry.copyWith(songs: [...entry.songs, info]);
    playlists.refresh();
    _persistPlaylists();
    return true;
  }

  void removeSong(String playlistId, LxMusicInfo info) {
    final idx = playlists.indexWhere((e) => e.id == playlistId);
    if (idx < 0) return;
    final entry = playlists[idx];
    playlists[idx] = entry.copyWith(
      songs: entry.songs
          .where((s) => s.dedupeKey != info.dedupeKey)
          .toList(),
    );
    playlists.refresh();
    _persistPlaylists();
  }

  // ===== 播放历史 =====

  /// 记录一首已起播的歌（MusicController 装载成功后调用）：
  /// 同曲去重顶到最前，超上限截尾。占位未解析轨不记
  /// （起播成功时已回填为已解析轨，lxInfo 仍在）。
  void recordPlayed(MusicTrack track) {
    if (track.title.isEmpty || track.pending != null) return;
    final lx = track.lxInfo;
    final entry = MusicHistoryEntry(
      key: lx != null ? 'lx:${lx.dedupeKey}' : 'url:${track.id}',
      title: track.title,
      artist: track.artist,
      cover: track.cover ?? lx?.img ?? '',
      playedAt: DateTime.now(),
      lx: lx,
      // 洛雪轨只存 lx（直链易失效，重播重新解析）；其余轨存轨道本体
      track: lx != null ? null : track,
    );
    history
      ..removeWhere((e) => e.key == entry.key)
      ..insert(0, entry);
    if (history.length > historyCap) {
      history.removeRange(historyCap, history.length);
    }
    history.refresh();
    _persistHistory();
  }

  void removeHistory(String key) {
    history
      ..removeWhere((e) => e.key == key)
      ..refresh();
    _persistHistory();
  }

  void clearHistory() {
    history
      ..clear()
      ..refresh();
    _persistHistory();
  }
}
