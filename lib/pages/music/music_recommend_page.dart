import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/music/lx_search_page.dart';
import 'package:ds_player/pages/music/music_settings_page.dart';
import 'package:ds_player/pages/music/lx_song_list_page.dart';
import 'package:ds_player/pages/music/widgets/lx_playlist_widgets.dart';
import 'package:ds_player/services/music/lx_platform_state.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐推荐（Pro 二级菜单「推荐」，xu 2026-12-14 录屏样式）：
/// 顶部搜索框（点进搜索页，底栏不再放搜索）→ 歌单/排行榜
/// 切换 + 右上源切换钮（两字名，下拉选酷我/酷狗/网易云/QQ）
/// → 歌单态带分类 chips 的推荐歌单网格，排行榜态榜单网格。
/// 点榜单/歌单进歌曲列表，播放经用户导入的洛雪音源解析。
class MusicRecommendPage extends StatefulWidget {
  const MusicRecommendPage({super.key});

  @override
  State<MusicRecommendPage> createState() => _MusicRecommendPageState();
}

class _MusicRecommendPageState extends State<MusicRecommendPage> {
  static const _categories = ['热门', '短视频', '经典', '情歌', '伤感', '怀旧'];

  bool _showCharts = false;
  String _category = '热门';
  final _browseKey = GlobalKey<LxBrowseSectionsState>();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => unawaited(goInstant<void>(() => const LxSearchPage())),
              child: Container(
                height: 42,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: AppColors.bgSurface,
                  borderRadius: BorderRadius.circular(999),
                  border: AppColors.cardBorder,
                ),
                child: Row(
                  children: [
                    Icon(Icons.search, size: 19, color: AppColors.text3),
                    const SizedBox(width: 8),
                    Text(
                      '搜索音乐、歌手…',
                      style: TextStyle(fontSize: 13.5, color: AppColors.text3),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            // 四个按钮一样大小、均匀一排（xu 2026-12-15：
            // 齿轮改「设置」胶囊，与歌单/排行榜/源切换同样式）
            child: Row(
              children: [
                Expanded(
                  child: _tabChip('歌单', !_showCharts,
                      () => setState(() => _showCharts = false)),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _tabChip('排行榜', _showCharts,
                      () => setState(() => _showCharts = true)),
                ),
                const SizedBox(width: 8),
                const Expanded(child: LxPlatformSwitcher()),
                const SizedBox(width: 8),
                Expanded(
                  // 设置钮显眼色（xu 2026-12-15：白色不显眼）：
                  // 橙色实心+白字加粗，与其他三钮等宽一排
                  child: _tabChip(
                    '设置',
                    false,
                    () => unawaited(pushInstant(
                      context,
                      const MusicSettingsPage(embedded: false),
                    )),
                    filled: const Color(0xFFE8590C),
                  ),
                ),
              ],
            ),
          ),
          if (!_showCharts)
            SizedBox(
              height: 38,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                itemCount: _categories.length,
                separatorBuilder: (context, i) => const SizedBox(width: 18),
                itemBuilder: (context, i) {
                  final cat = _categories[i];
                  final on = cat == _category;
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _category = cat),
                    child: Container(
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: on
                            ? AppColors.primary.withValues(alpha: 0.14)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        cat,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                          color: on ? AppColors.primary : AppColors.text2,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          Expanded(
            child: Obx(() {
              final platform = lxCurrentPlatform.value;
              return RefreshIndicator(
                onRefresh: () =>
                    _browseKey.currentState?.reload() ?? Future.value(),
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: EdgeInsets.only(
                      bottom: 110 + MediaQuery.paddingOf(context).bottom),
                  children: [
                    LxBrowseSections(
                      key: _browseKey,
                      platform: platform,
                      section: _showCharts ? 'charts' : 'playlists',
                      category: _category,
                      onOpen: (ref) => unawaited(
                          goInstant<void>(() => LxSongListPage.fromRef(ref: ref))),
                    ),
                  ],
                ),
              );
            }),
          ),
        ],
      ),
    );
  }

  Widget _tabChip(String label, bool on, VoidCallback onTap,
      {Color? filled}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(vertical: 7),
        decoration: BoxDecoration(
          color: filled ?? (on ? AppColors.primary : AppColors.bgSurface),
          borderRadius: BorderRadius.circular(999),
          border: on || filled != null ? null : AppColors.cardBorder,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight:
                on || filled != null ? FontWeight.w700 : FontWeight.w400,
            color: on || filled != null ? Colors.white : AppColors.text2,
          ),
        ),
      ),
    );
  }
}
