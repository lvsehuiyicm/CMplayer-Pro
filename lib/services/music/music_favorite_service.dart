import 'package:ds_player/services/music/music_track.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:get/get.dart';

/// 「我的音乐」Hive 收藏（docs/music/MUSIC-PLAYER-DESIGN.md §五/§六）：
/// 盒 key = track.id（url md5，天然去重），值 = MusicTrack JSON
/// （headers 完整保留——防盗链源收藏后重播不失效）。
class MusicFavoriteService extends GetxService {
  static MusicFavoriteService get to => Get.find();

  /// addedAt 倒序（Rx：列表页/收藏按钮点亮态直接订阅）
  final favorites = RxList<MusicTrack>();

  @override
  void onInit() {
    super.onInit();
    _load();
  }

  void _load() {
    // 显式 clear+addAll+refresh：assignAll 在「清空」场景不可靠（收藏页
    // 清空不刷新的实锤根因，FavoriteService 同款处理）
    final entries = GStorage.musicFav.toMap().values
        .whereType<Map>()
        .map(MusicTrack.fromJson)
        .toList()
      ..sort((a, b) => b.addedAt.compareTo(a.addedAt));
    favorites
      ..clear()
      ..addAll(entries)
      ..refresh();
  }

  bool isFav(String url) {
    final id = url.isEmpty ? '' : musicTrackId(url);
    return id.isNotEmpty && GStorage.musicFav.containsKey(id);
  }

  // 注：put/delete 内存写同步可见，clear 非同步——每个写操作后统一
  // await 再 _load，保证 Rx 状态与盒一致（hive_ce 实测 clear 异步）
  /// 收藏（已存在返回 false 不重复写；headers 随完整轨道保留）
  Future<bool> add(MusicTrack track) async {
    if (GStorage.musicFav.containsKey(track.id)) return false;
    // 新收藏不带失效标记（队列里置灰轨重新收藏后仍显失效的旧坑）
    final json = track.toJson()..['broken'] = false;
    await GStorage.musicFav.put(track.id, json);
    _load();
    return true;
  }

  Future<bool> removeById(String id) async {
    if (!GStorage.musicFav.containsKey(id)) return false;
    await GStorage.musicFav.delete(id);
    _load();
    return true;
  }

  Future<bool> removeByUrl(String url) => url.isEmpty
      ? Future.value(false)
      : removeById(musicTrackId(url));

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

  /// 起播成功清失效标记（审计：收藏失效不恢复——直链恢复后
  /// 仍永久置灰）。无标记/未收藏时零写入。
  Future<void> markOk(String id) async {
    final raw = GStorage.musicFav.get(id);
    if (raw is! Map || raw['broken'] != true) return;
    final m = Map<String, dynamic>.from(raw)..['broken'] = false;
    await GStorage.musicFav.put(id, m);
    _load();
  }

  /// 播放页/迷你条收藏按钮：返回 true=已收藏（点亮），false=已取消
  Future<bool> toggle(MusicTrack track) async {
    if (GStorage.musicFav.containsKey(track.id)) {
      await GStorage.musicFav.delete(track.id);
      _load();
      return false;
    }
    final json = track.toJson()..['broken'] = false;
    await GStorage.musicFav.put(track.id, json);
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
          await GStorage.musicFav.put(track.id, track.toJson());
          count++;
        }
      }
    }
    _load();
    return count;
  }
}
