import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';

/// 阅读器顶栏（docs/reader/READER-DESIGN.md §4.3）：返回（仅全屏沉浸）/章节名/
/// 章节列表/设置/全屏切换。chrome 色走 AppColors（跟随日/夜场）。
class ReaderTopBar extends StatelessWidget {
  const ReaderTopBar({
    super.key,
    required this.title,
    required this.immersive,
    required this.onChapters,
    required this.onSettings,
    this.onBack,
    this.onFullscreen,
    this.onDownload,
    this.onSearch,
    this.onBookmark,
    this.onBookmarks,
    this.onNotes,
    this.seedNode,
  });

  final String title;
  final bool immersive;

  /// 全屏沉浸壳：返回关全屏回详情
  final VoidCallback? onBack;
  final VoidCallback onChapters;
  final VoidCallback onSettings;

  /// 内嵌形态：进入全屏阅读路由
  final VoidCallback? onFullscreen;

  /// 下载整本（仅小说在线模式；离线书不显示）
  final VoidCallback? onDownload;

  // 听书入口只在底栏（旧版顶/底双入口残留，顶栏还挤爆窄屏）
  final VoidCallback? onSearch;
  final VoidCallback? onBookmark;
  final VoidCallback? onBookmarks;
  final VoidCallback? onNotes;

  /// chrome 焦点移交种子（升级稿 §8.2）：OK 唤出 chrome 时焦点落
  /// 第一个可见按钮，方向键自然落入 SDK 默认遍历（修 TV 不可达实锤）
  final FocusNode? seedNode;

  @override
  Widget build(BuildContext context) {
    final firstIsBack = onBack != null;
    // 内嵌态 seed 落「沉浸阅读」钮（四期用户实锤：OK 唤出 chrome 后焦点
    // 直达全屏入口，再按 OK 即进全屏两步直达）；全屏态 seed 落返回钮
    final fullscreenSeed =
        !immersive && onFullscreen != null && seedNode != null;
    // 次要动作：宽屏平铺、窄屏收进溢出菜单。旧版新增书签钮后
    // 顶栏最多 9 个 48dp 钮，360dp 窄屏直接溢出黄黑条
    final secondary = <(IconData, String, VoidCallback)>[
      if (onSearch != null) (Icons.search_outlined, '全书搜索', onSearch!),
      if (onBookmarks != null)
        (Icons.bookmarks_outlined, '书签列表', onBookmarks!),
      if (onNotes != null)
        (Icons.sticky_note_2_outlined, '划线笔记', onNotes!),
      if (onDownload != null)
        (Icons.download_outlined, '下载整本', onDownload!),
      if (!immersive && onFullscreen != null)
        (Icons.fullscreen, '沉浸阅读', onFullscreen!),
    ];
    Widget btn(IconData icon, String tip, VoidCallback? cb,
            {FocusNode? focusNode}) =>
        IconButton(
          focusNode: focusNode,
          icon: Icon(icon),
          color: AppColors.text1,
          tooltip: tip,
          onPressed: cb,
        );
    return Material(
      color: AppColors.bgSurface.withValues(alpha: 0.92),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 48,
          child: LayoutBuilder(
            builder: (context, cons) {
              // 主钮（返回/章节/加书签/设置）+ 次要钮 + 标题最小宽
              final primaryCount = (firstIsBack ? 1 : 0) +
                  2 +
                  (onBookmark != null ? 1 : 0);
              final narrow =
                  cons.maxWidth < (primaryCount + secondary.length) * 48 + 72;
              return Row(
                children: [
                  // 返回钮：全屏沉浸=关全屏回详情；内嵌预览=退详情页
                  if (firstIsBack)
                    btn(Icons.arrow_back, '返回', onBack,
                        focusNode: fullscreenSeed ? null : seedNode),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          TextStyle(color: AppColors.text1, fontSize: 15),
                    ),
                  ),
                  btn(Icons.menu_book_outlined, '章节列表', onChapters,
                      // 窄屏沉浸钮进溢出菜单，seed 改落章节钮不丢焦点
                      focusNode: (!firstIsBack && !fullscreenSeed) ||
                              (narrow && fullscreenSeed)
                          ? seedNode
                          : null),
                  if (!narrow)
                    for (final (icon, tip, cb) in secondary.take(1))
                      btn(icon, tip, cb),
                  if (onBookmark != null)
                    btn(Icons.bookmark_add_outlined, '加书签', onBookmark),
                  if (!narrow)
                    for (final (icon, tip, cb) in secondary.skip(1))
                      btn(icon, tip, cb,
                          focusNode: fullscreenSeed &&
                                  tip == '沉浸阅读'
                              ? seedNode
                              : null),
                  btn(Icons.text_fields, '阅读设置', onSettings),
                  if (narrow && secondary.isNotEmpty)
                    PopupMenuButton<int>(
                      icon: Icon(Icons.more_vert, color: AppColors.text1),
                      tooltip: '更多',
                      onSelected: (i) => secondary[i].$3(),
                      itemBuilder: (_) => [
                        for (var i = 0; i < secondary.length; i++)
                          PopupMenuItem<int>(
                            value: i,
                            child: Row(
                              children: [
                                Icon(secondary[i].$1, size: 20),
                                const SizedBox(width: 12),
                                Text(secondary[i].$2),
                              ],
                            ),
                          ),
                      ],
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
