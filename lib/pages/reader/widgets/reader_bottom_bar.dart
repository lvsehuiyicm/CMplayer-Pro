import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 阅读器底栏：上一章 · 「12 / 3702」 · 下一章
/// （复用详情页集数标签视觉语言，docs/reader/READER-DESIGN.md §4.3）
///
/// TV（六期补丁）：边界章按钮**永不禁用**——disabled TextButton 被框架
/// 强制不可聚焦，遥控焦点会跳过它（用户实锤「上一章没法获取焦点」）；
/// 边界时按钮保持可焦，OK 给 toast 反馈。
class ReaderBottomBar extends StatefulWidget {
  const ReaderBottomBar({
    super.key,
    required this.controller,
    this.onTts,
    this.onSettings,
  });

  final ReaderController controller;
  final VoidCallback? onTts;
  final VoidCallback? onSettings;

  @override
  State<ReaderBottomBar> createState() => _ReaderBottomBarState();
}

class _ReaderBottomBarState extends State<ReaderBottomBar> {
  /// 拖动中的目标章：只更新显示，松手才真正跳章——旧版
  /// onChanged 逐章 openChapter，拖过几十章就加载几十次
  int? _dragChapter;

  ReaderController get controller => widget.controller;
  VoidCallback? get onTts => widget.onTts;
  VoidCallback? get onSettings => widget.onSettings;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.bgSurface.withValues(alpha: 0.92),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 96,
          child: Obx(() {
            final total = controller.chapterTotal;
            final cur = _dragChapter ?? controller.chapterIndex;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Slider(
                        value: total <= 1 ? 0 : cur / (total - 1),
                        onChanged: total <= 1
                            ? null
                            : (v) => setState(() => _dragChapter =
                                (v * (total - 1)).round()),
                        onChangeEnd: total <= 1
                            ? null
                            : (v) {
                                final target =
                                    (v * (total - 1)).round();
                                setState(() => _dragChapter = null);
                                if (target !=
                                    controller.chapterIndex) {
                                  controller.openChapter(target);
                                }
                              },
                      ),
                    ),
                    if (onTts != null)
                      IconButton(
                        icon: const Icon(Icons.headphones_outlined),
                        tooltip: '听书',
                        onPressed: onTts,
                      ),
                    if (onSettings != null)
                      IconButton(
                        icon: const Icon(Icons.tune_outlined),
                        tooltip: '设置',
                        onPressed: onSettings,
                      ),
                  ],
                ),
                Row(
              children: [
                Expanded(
                  child: TextButton(
                    onPressed: () {
                      if (cur > 0) {
                        controller.prevChapter();
                      } else {
                        SmartDialog.showToast('已经是第一章了');
                      }
                    },
                    child: Text(
                      '上一章',
                      style: TextStyle(
                        color: cur > 0 ? AppColors.text1 : AppColors.text2,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
                Text(
                  '${cur + 1} / $total',
                  style: TextStyle(color: AppColors.text2, fontSize: 13),
                ),
                Expanded(
                  child: TextButton(
                    onPressed: () {
                      if (cur < total - 1) {
                        controller.nextChapter();
                      } else {
                        SmartDialog.showToast('已经是最后一章了');
                      }
                    },
                    child: Text(
                      '下一章',
                      style: TextStyle(
                        color: cur < total - 1
                            ? AppColors.text1
                            : AppColors.text2,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
                ],
                ),
              ],
            );
          }),
        ),
      ),
    );
  }
}
