import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/music/lx_source_manage_page.dart';
import 'package:ds_player/pages/music/widgets/lx_song_actions.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_platform_state.dart';
import 'package:ds_player/services/music/lx_search_service.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐搜索（Pro 二级菜单「搜索」）：酷我/QQ/网易云平台搜索，
/// 点结果经用户导入的洛雪音源解析直链后播放。
/// 无音源时搜索照常可用，点播引导去音源管理导入。
class LxSearchPage extends StatefulWidget {
  const LxSearchPage({super.key});

  @override
  State<LxSearchPage> createState() => _LxSearchPageState();
}

class _LxSearchPageState extends State<LxSearchPage> {
  static const _qualitys = ['128k', '320k', 'flac'];
  static const _qualityLabels = {
    '128k': '标准 128k',
    '320k': '高品质 320k',
    'flac': '无损 FLAC',
  };

  final _keyword = TextEditingController();
  // 平台与推荐页源切换共用同一真源
  RxString get _platform => lxCurrentPlatform;
  late final _quality = Pref.lxMusicQuality.obs;
  final _results = RxList<LxMusicInfo>();
  final _searching = false.obs;
  final _error = ''.obs;
  final _resolvingKey = ''.obs;
  int _page = 1;
  bool _hasMore = false;
  String _lastKeyword = '';
  final _history = RxList<String>(Pref.musicSearchHistory);

  @override
  void dispose() {
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _search({bool more = false}) async {
    final kw = _keyword.text.trim();
    if (kw.isEmpty || _searching.value) return;
    if (!more) _history.assignAll(Pref.addMusicSearchHistory(kw));
    _searching.value = true;
    _error.value = '';
    try {
      final page = more ? _page + 1 : 1;
      final list = await LxSearchService.search(_platform.value, kw,
          page: page);
      _page = page;
      _lastKeyword = kw;
      _hasMore = list.length >= LxSearchService.pageSize;
      if (more) {
        _results.addAll(list);
      } else {
        _results.assignAll(list);
      }
      _results.refresh();
      if (!more && list.isEmpty) _error.value = '没有搜到相关歌曲';
    } catch (e) {
      _error.value = '$e';
    } finally {
      _searching.value = false;
    }
  }

  /// 点歌起播：**整列搜索结果入队**（2026-12-14 xu：播放方式要能
  /// 用）——点中曲先实解析（失败当场报错不换队），其余为洛雪占位轨
  /// 播到才懒解析。共享实现见 lx_song_actions.playLxList，
  /// 榜单/歌单/历史同口径；歌词由 MusicController 起播后后台补。
  Future<void> _play(LxMusicInfo info) async {
    final key = info.dedupeKey;
    if (_resolvingKey.value.isNotEmpty) return;
    _resolvingKey.value = key;
    try {
      final results = List<LxMusicInfo>.of(_results);
      var startIndex =
          results.indexWhere((e) => e.dedupeKey == info.dedupeKey);
      if (startIndex < 0) {
        results.insert(0, info);
        startIndex = 0;
      }
      await playLxList(results, startIndex);
    } catch (e) {
      SmartDialog.showToast('$e');
    } finally {
      _resolvingKey.value = '';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Row(
              children: [
                Expanded(
                  child: ClearableTextField(
                    controller: _keyword,
                    decoration: const InputDecoration(
                      hintText: '歌名 / 歌手 / 专辑',
                      prefixIcon: Icon(Icons.search, size: 20),
                    ),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => unawaited(_search()),
                  ),
                ),
                const SizedBox(width: 10),
                Obx(() {
                  final searching = _searching.value;
                  return FilledButton(
                    onPressed:
                        searching ? null : () => unawaited(_search()),
                    child: Text(searching ? '搜索中…' : '搜索'),
                  );
                }),
                // 音源管理（原标题卡行右上图标，标题行取消后挪这里；
                // 「我的」设置音源板块也有同一入口）
                IconButton(
                  icon: const Icon(Icons.library_music_outlined, size: 22),
                  tooltip: '音源管理',
                  onPressed: () =>
                      goInstant<void>(() => const LxSourceManagePage()),
                ),
              ],
            ),
          ),
          _chipRow(),
          _sourceHint(),
          Expanded(child: _body()),
        ],
      ),
    );
  }

  Widget _chipRow() {
    return Obx(() {
      final platform = _platform.value;
      final quality = _quality.value;
      // 平台 chips 按当前音源声明动态列（xu 2026-12-15 纠正）：
      // 只列声明里可搜索的平台，无声明回落四家
      final platforms =
          lxSearchPlatformKeys(LxSourceService.to.currentDeclaredKeys);
      Widget chip(String label, bool on, VoidCallback onTap) {
        return Padding(
          padding: const EdgeInsets.only(right: 8),
          child: DsFocusable(
            showBadge: false,
            borderRadius: 999,
            focusFill: true,
            onActivate: onTap,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                decoration: BoxDecoration(
                  color: on ? AppColors.primary : AppColors.bgHover,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                    color: on ? AppColors.bgSurface : AppColors.text2,
                  ),
                ),
              ),
            ),
          ),
        );
      }

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final p in platforms)
              chip(LxSourceService.to.declaredNameOf(p), platform == p, () {
                if (_platform.value == p) return;
                _platform.value = p;
                if (_lastKeyword.isNotEmpty) unawaited(_search());
              }),
                  ],
                ),
              ),
            ),
            PopupMenuButton<String>(
              tooltip: '音质',
              initialValue: quality,
              onSelected: (q) {
                _quality.value = q;
                Pref.lxMusicQuality = q;
              },
              itemBuilder: (_) => [
                for (final q in _qualitys)
                  PopupMenuItem(value: q, child: Text(_qualityLabels[q]!)),
              ],
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: AppColors.bgHover,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.high_quality_outlined,
                        size: 15, color: AppColors.text2),
                    const SizedBox(width: 4),
                    Text(_qualityLabels[quality] ?? quality,
                        style: TextStyle(
                            fontSize: 12.5, color: AppColors.text2)),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _sourceHint() {
    return Obx(() {
      final svc = LxSourceService.to;
      final has = svc.sources.any((e) => e.enabled);
      if (has) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => goInstant<void>(() => const LxSourceManagePage()),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: AppColors.bgHover.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline, size: 17, color: AppColors.text2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '还没有可用的洛雪音源，点这里导入后才能播放',
                    style: TextStyle(fontSize: 12.5, color: AppColors.text2),
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: AppColors.text3),
              ],
            ),
          ),
        ),
      );
    });
  }

  Widget _body() {
    return Obx(() {
      final searching = _searching.value;
      final error = _error.value;
      final results = List<LxMusicInfo>.of(_results);
      final resolvingKey = _resolvingKey.value;
      if (searching && results.isEmpty) {
        return const Center(child: CircularProgressIndicator());
      }
      if (results.isEmpty) {
        if (error.isNotEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                error,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: AppColors.text3),
              ),
            ),
          );
        }
        // 搜索记录（Pro 0.0.30，同搜书）：点一条直接再搜
        final history = List<String>.of(_history);
        if (history.isEmpty) {
          return Center(
            child: Text('输入歌名或歌手，点搜索',
                style: TextStyle(fontSize: 13, color: AppColors.text3)),
          );
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            Row(
              children: [
                Text('搜索记录',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text2)),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    Pref.clearMusicSearchHistory();
                    _history.clear();
                  },
                  child: const Text('清空'),
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final kw in history)
                  InputChip(
                    label: Text(kw),
                    onPressed: () {
                      _keyword.text = kw;
                      unawaited(_search());
                    },
                    onDeleted: () {
                      Pref.removeMusicSearchHistory(kw);
                      _history.remove(kw);
                    },
                  ),
              ],
            ),
          ],
        );
      }
      return ListView.builder(
        padding: EdgeInsets.fromLTRB(
            12, 8, 12, 90 + MediaQuery.paddingOf(context).bottom),
        itemCount: results.length + 1,
        itemBuilder: (context, i) {
          if (i == results.length) {
            if (!_hasMore) return const SizedBox(height: 8);
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: TextButton(
                  onPressed:
                      searching ? null : () => unawaited(_search(more: true)),
                  child: Text(searching ? '加载中…' : '加载更多'),
                ),
              ),
            );
          }
          final info = results[i];
          return LxSongTile(
            info: info,
            resolving: resolvingKey == info.dedupeKey,
            onTap: () => unawaited(_play(info)),
          );
        },
      );
    });
  }
}
