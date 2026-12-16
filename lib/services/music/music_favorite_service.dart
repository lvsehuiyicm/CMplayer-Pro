import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:get/get.dart';

/// 「我的音乐」Hive 收藏（docs/music/MUSIC-PLAYER-DESIGN.md §五/§六）：
/// 盒 key = 歌曲身份键（洛雪轨按平台+songmid、其余按 url
/// md5），值 = MusicTrack JSON（含再解析素材，headers 完整
/// 保留）。旧实现恒用直链 url md5：洛雪直链每次解析都变，
/// 同一首歌重复收藏成多条、重播时收藏态不亮（审计小项：
/// 收藏身份）。旧盒里 url 键条目仍认（isFav 双键查）。
class MusicFavoriteService extends GetxService {
  static MusicFavoriteService get to => Get.find();

  /// addedAt 倒序（Rx：列表页/收藏按钮点亮态直接订阅）
  final favorites = RxList<MusicTrack>();

  /// 歌曲身份键：洛雪轨与直链无关，同曲恒同键
  static String favKeyOf(MusicTrack track) {
    final lx = track.lxInfo;
    return lx != null ? musicTrackId('lx:${lx.dedupeKey}') : track.id;
  }

  /// 身份键 + 旧 url 键（存量收藏兼容）
  static Set<String> _keysOf(MusicTrack track) =>
      {favKeyOf(track), track.id};

  @override
  void onInit() {
    super.onInit();
    _load();
  }

  void _load() {
    // 显式 clear+addAll+refresh：assignAll 在「清空」场景不可靠（收藏页
    // 清空不刷新的实锤根因，FavoriteService 同款处理）。
    // 同身份重复条目（旧 url 键时代同曲多条）只留最新一条，
    // 多余盒键顺手清掉，不让列表里一首歌出现多次。
    final raw = GStorage.musicFav.toMap().entries
        .where((e) => e.value is Map)
        .map((e) => (key: e.key.toString(), track: MusicTrack.fromJson(e.value as Map)))
        .toList()
      ..sort((a, b) => b.track.addedAt.compareTo(a.track.addedAt));
    final seen = <String>{};
    final entries = <MusicTrack>[];
    for (final e in raw) {
      if (!seen.add(favKeyOf(e.track))) {
        GStorage.musicFav.delete(e.key);
        continue;
      }
      entries.add(e.track);
    }
    favorites
      ..clear()
      ..addAll(entries)
      ..refresh();
  }

  bool isFav(String url) {
    final id = url.isEmpty ? '' : musicTrackId(url);
    return id.isNotEmpty && GStorage.musicFav.containsKey(id);
  }

  /// 按歌曲身份判收藏（洛雪轨直链变了也认）
  bool isFavTrack(MusicTrack track) =>
      _keysOf(track).any(GStorage.musicFav.containsKey);

  // 注：put/delete 内存写同步可见，clear 非同步——每个写操作后统一
  // await 再 _load，保证 Rx 状态与盒一致（hive_ce 实测 clear 异步）
  /// 收藏（已存在返回 false 不重复写；headers 随完整轨道保留）
  Future<bool> add(MusicTrack track) async {
    if (isFavTrack(track)) return false;
    // 新收藏不带失效标记（队列里置灰轨重新收藏后仍显失效的旧坑）
    final json = track.toJson()..['broken'] = false;
    await GStorage.musicFav.put(favKeyOf(track), json);
    _load();
    return true;
  }

  Future<bool> removeById(String id) async {
    if (!GStorage.musicFav.containsKey(id)) return false;
    await GStorage.musicFav.delete(id);
    _load();
    return true;
  }

  /// 按轨道移除（身份键+旧 url 键一并删）
  Future<bool> removeTrack(MusicTrack track) async {
    var removed = false;
    for (final k in _keysOf(track)) {
      if (GStorage.musicFav.containsKey(k)) {
        await GStorage.musicFav.delete(k);
        removed = true;
      }
    }
    if (removed) _load();
    return removed;
  }

  Future<bool> removeByUrl(String url) => url.isEmpty
      ? Future.value(false)
      : removeById(musicTrackId(url));

  String? _existingKeyOf(MusicTrack track) {
    for (final k in _keysOf(track)) {
      if (GStorage.musicFav.containsKey(k)) return k;
    }
    return null;
  }

  /// 失效标记（设计 §六-5：起播 404 置灰标记，不自动删除）
  Future<void> markBroken(String id) async {
    final raw = GStorage.musicFav.get(id);
    if (raw is! Map) return;
    final m = Map<String, dynamic>.from(raw);
    if (m['broken'] == true) return;
    m['broken'] = true;
    await GStorage.musicFav.put(id, m);
    _load();
  }

  Future<void> markBrokenTrack(MusicTrack track) async {
    final key = _existingKeyOf(track);
    if (key != null) await markBroken(key);
  }

  /// 起播成功清失效标记（审计：收藏失效不恢复——直链恢复后
  /// 仍永久置灰）。无标记/未收藏时零写入。
  Future<void> markOk(String id) async {
    final raw = GStorage.musicFav.get(id);
    if (raw is! Map || raw['broken'] != true) return;
    final m = Map<String, dynamic>.from(raw)..['broken'] = false;
    await GStorage.musicFav.put(id, m);
    _load();
  }

  Future<void> markOkTrack(MusicTrack track) async {
    final key = _existingKeyOf(track);
    if (key != null) await markOk(key);
  }

  /// 播放页/迷你条收藏按钮：返回 true=已收藏（点亮），false=已取消
  Future<bool> toggle(MusicTrack track) async {
    if (isFavTrack(track)) {
      await removeTrack(track);
      return false;
    }
    final json = track.toJson()..['broken'] = false;
    await GStorage.musicFav.put(favKeyOf(track), json);
    _load();
    return true;
  }

  /// 标题/源名模糊搜索（内存过滤，量级 <千）
  List<MusicTrack> search(String keyword) {
    final kw = keyword.trim().toLowerCase();
    if (kw.isEmpty) return List.of(favorites);
    return favorites
        .where((t) =>
            t.title.toLowerCase().contains(kw) ||
            t.artist.toLowerCase().contains(kw) ||
            (t.siteName ?? '').toLowerCase().contains(kw))
        .toList();
  }

  /// 备份恢复后的重载入口（BACKUP-RESTORE §5.5 分发重载）
  void reloadFromBox() => _load();

  Future<void> clear() async {
    await GStorage.musicFav.clear();
    // 清空语义闭环（G2d）：作废 L1 备份，防「清空后下次启动整箱复活」
    BoxBackups.musicFav.discard();
    _load();
  }

  // ===== 导入导出（「我的音乐」管理页用，与 FavoriteService 同形）=====

  String exportJson() => JsonUtils.encode({
        'tracks': [for (final t in favorites) t.toJson()],
      });

  /// 返回导入条数
  Future<int> importJson(String content) async {
    final json = JsonUtils.parseStrict(content);
    if (json is! Map || json['tracks'] is! List) {
      throw const FormatException('格式错误：缺少 tracks');
    }
    var count = 0;
    for (final raw in json['tracks'] as List) {
      if (raw is Map) {
        final track = MusicTrack.fromJson(raw);
        if (track.id.isNotEmpty && track.url.isNotEmpty) {
          final key = favKeyOf(track);
          if (!GStorage.musicFav.containsKey(key)) count++;
          await GStorage.musicFav.put(key, track.toJson());
        }
      }
    }
    _load();
    return count;
  }
}
