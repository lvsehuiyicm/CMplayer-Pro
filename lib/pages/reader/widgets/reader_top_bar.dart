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
    this.onTts,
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

  /// 听书（系统 TTS，Pro）
  final VoidCallback? onTts;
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
    return Material(
      color: AppColors.bgSurface.withValues(alpha: 0.92),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              // 返回钮：全屏沉浸=关全屏回详情；内嵌预览=退详情页回来源列表
              //（单图预览无其他出口，用户实锤补齐）
              if (firstIsBack)
                IconButton(
                  focusNode: fullscreenSeed ? null : seedNode,
                  icon: const Icon(Icons.arrow_back),
                  color: AppColors.text1,
                  onPressed: onBack,
                ),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppColors.text1, fontSize: 15),
                ),
              ),
              IconButton(
                focusNode: !firstIsBack && !fullscreenSeed ? seedNode : null,
                icon: const Icon(Icons.menu_book_outlined),
                color: AppColors.text1,
                tooltip: '章节列表',
                onPressed: onChapters,
              ),
              if (onSearch != null)
                IconButton(
                  icon: const Icon(Icons.search_outlined),
                  color: AppColors.text1,
                  tooltip: '全书搜索',
                  onPressed: onSearch,
                ),
              if (onBookmark != null)
                IconButton(
                  icon: const Icon(Icons.bookmark_add_outlined),
                  color: AppColors.text1,
                  tooltip: '加书签',
                  onPressed: onBookmark,
                ),
              if (onBookmarks != null)
                IconButton(
                  icon: const Icon(Icons.bookmarks_outlined),
                  color: AppColors.text1,
                  tooltip: '书签列表',
                  onPressed: onBookmarks,
                ),
              if (onNotes != null)
                IconButton(
                  icon: const Icon(Icons.sticky_note_2_outlined),
                  color: AppColors.text1,
                  tooltip: '划线笔记',
                  onPressed: onNotes,
                ),
              IconButton(
                icon: const Icon(Icons.text_fields),
                color: AppColors.text1,
                tooltip: '阅读设置',
                onPressed: onSettings,
              ),
              if (onTts != null)
                IconButton(
                  icon: const Icon(Icons.headphones_outlined),
                  color: AppColors.text1,
                  tooltip: '听书',
                  onPressed: onTts,
                ),
              if (onDownload != null)
                IconButton(
                  icon: const Icon(Icons.download_outlined),
                  color: AppColors.text1,
                  tooltip: '下载整本',
                  onPressed: onDownload,
                ),
              if (!immersive && onFullscreen != null)
                IconButton(
                  focusNode: fullscreenSeed ? seedNode : null,
                  icon: const Icon(Icons.fullscreen),
                  color: AppColors.text1,
                  tooltip: '沉浸阅读',
                  onPressed: onFullscreen,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
