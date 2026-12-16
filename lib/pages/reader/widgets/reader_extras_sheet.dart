import 'dart:async' show unawaited;
import 'dart:io' show File;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/services/book/reader_extras_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 阅读 extras 弹层（Pro 0.0.23）：划线笔记列表/导出、全书搜索、
/// 净化替换规则、笔记输入、图片放大。三阅读器共用。

Future<String?> showNoteInputDialog(BuildContext context,
    {String initial = ''}) async {
  final controller = TextEditingController(text: initial);
  final result = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('写笔记'),
      content: TextField(
        controller: controller,
        autofocus: true,
        maxLines: 4,
        decoration: const InputDecoration(hintText: '记下想法…'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.of(dialogContext).pop(controller.text.trim()),
          child: const Text('保存'),
        ),
      ],
    ),
  );
  controller.dispose();
  return result;
}

Future<void> showAnnotationsSheet(
  BuildContext context, {
  required String bookKey,
  required String bookTitle,
  required List<String> chapterTitles,
  required void Function(int chapter, String quote) onJump,
}) async {
  await showAppSheetBox<void>(
    context,
    builder: (sheetContext) => StatefulBuilder(
      builder: (_, setSheetState) {
        final list = ReaderExtras.loadAnnotations(bookKey);
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * 0.75,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text('划线笔记',
                            style: TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600)),
                      ),
                      TextButton.icon(
                        onPressed: list.isEmpty
                            ? null
                            : () async {
                                await Clipboard.setData(ClipboardData(
                                  text: ReaderExtras.exportAnnotations(
                                      bookTitle, list, chapterTitles),
                                ));
                                SmartDialog.showToast('笔记已复制，可粘贴导出');
                              },
                        icon: const Icon(Icons.ios_share_outlined, size: 18),
                        label: const Text('导出'),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: list.isEmpty
                      ? const Center(
                          child: Text('还没有划线，长按选中文字点「划线」'))
                      : ListView.builder(
                          itemCount: list.length,
                          itemBuilder: (_, i) {
                            final a = list[list.length - 1 - i];
                            final title = a.chapter < chapterTitles.length
                                ? chapterTitles[a.chapter]
                                : '第 ${a.chapter + 1} 章';
                            return ListTile(
                              title: Text(a.quote,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis),
                              subtitle: Text(
                                a.note.isEmpty
                                    ? title
                                    : '$title\n笔记：${a.note}',
                              ),
                              isThreeLine: a.note.isNotEmpty,
                              trailing: IconButton(
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () async {
                                  await ReaderExtras.removeAnnotation(
                                      bookKey, a.id);
                                  setSheetState(() {});
                                },
                              ),
                              onTap: () {
                                Navigator.of(sheetContext).pop();
                                onJump(a.chapter, a.quote);
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}


/// 书签列表（txt/在线/PDF 共用）：点条目跳转，尾部删除。
/// 此前这三处书签只写不读，加了也找不回来。
Future<void> showBookmarksSheet(
  BuildContext context, {
  required String bookKey,
  required void Function(int chapter, double ratio) onJump,
  String unit = '章',
}) async {
  await showAppSheetBox<void>(
    context,
    builder: (sheetContext) => StatefulBuilder(
      builder: (_, setSheetState) {
        final marks = NovelDownloadService.loadBookmarks(bookKey);
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * 0.7,
            child: Column(
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('书签',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                ),
                Expanded(
                  child: marks.isEmpty
                      ? const Center(child: Text('还没有书签，点顶栏书签图标添加'))
                      : ListView.builder(
                          itemCount: marks.length,
                          itemBuilder: (_, i) {
                            final mark = marks[marks.length - 1 - i];
                            final chapter =
                                (mark['chapter'] as num?)?.toInt() ?? 0;
                            final ratio =
                                (mark['ratio'] as num?)?.toDouble() ?? 0;
                            return ListTile(
                              leading:
                                  const Icon(Icons.bookmark_outline),
                              title: Text(
                                mark['label']?.toString() ??
                                    '第 ${chapter + 1} $unit',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                  '第 ${chapter + 1} $unit'
                                  '${ratio > 0 ? ' · ${(ratio * 100).round()}%' : ''}'),
                              trailing: IconButton(
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () async {
                                  final all =
                                      NovelDownloadService.loadBookmarks(
                                          bookKey);
                                  all.removeWhere((m) =>
                                      m['chapter'] == mark['chapter'] &&
                                      m['time'] == mark['time'] &&
                                      m['ratio'] == mark['ratio']);
                                  await NovelDownloadService
                                      .saveBookmarks(bookKey, all);
                                  setSheetState(() {});
                                },
                              ),
                              onTap: () {
                                Navigator.of(sheetContext).pop();
                                onJump(chapter, ratio);
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

Future<void> showBookSearchSheet(
  BuildContext context, {
  required String bookKey,
  required int chapterTotal,
  required void Function(int chapter, double ratio) onJump,
}) async {
  await showAppSheetBox<void>(
    context,
    builder: (_) => _BookSearchSheet(
      bookKey: bookKey,
      chapterTotal: chapterTotal,
      onJump: onJump,
    ),
  );
}

class _BookSearchSheet extends StatefulWidget {
  const _BookSearchSheet({
    required this.bookKey,
    required this.chapterTotal,
    required this.onJump,
  });

  final String bookKey;
  final int chapterTotal;
  final void Function(int chapter, double ratio) onJump;

  @override
  State<_BookSearchSheet> createState() => _BookSearchSheetState();
}

class _BookSearchSheetState extends State<_BookSearchSheet> {
  final TextEditingController _controller = TextEditingController();
  List<BookSearchHit> _hits = const [];
  bool _searching = false;
  bool _searched = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final q = _controller.text.trim();
    if (q.isEmpty || _searching) return;
    setState(() => _searching = true);
    final hits =
        await ReaderExtras.searchBook(widget.bookKey, widget.chapterTotal, q);
    if (!mounted) return;
    setState(() {
      _hits = hits;
      _searched = true;
      _searching = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.8,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      autofocus: true,
                      decoration: const InputDecoration(
                        hintText: '搜全书一句话…',
                        isDense: true,
                      ),
                      onSubmitted: (_) => unawaited(_run()),
                    ),
                  ),
                  TextButton(
                    onPressed: _searching ? null : () => unawaited(_run()),
                    child: const Text('搜索'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _searching
                  ? const Center(child: CircularProgressIndicator())
                  : !_searched
                      ? const Center(child: Text('输入关键词搜整本书'))
                      : _hits.isEmpty
                          ? const Center(child: Text('全书没找到'))
                          : ListView.builder(
                              itemCount: _hits.length,
                              itemBuilder: (_, i) {
                                final hit = _hits[i];
                                return ListTile(
                                  dense: true,
                                  title: Text(hit.snippet,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis),
                                  subtitle: Text(hit.chapterTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                  onTap: () {
                                    Navigator.of(context).pop();
                                    widget.onJump(hit.chapter, hit.ratio);
                                  },
                                );
                              },
                            ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> showReplaceRulesSheet(BuildContext context,
    {VoidCallback? onChanged}) async {
  await showAppSheetBox<void>(
    context,
    builder: (sheetContext) => StatefulBuilder(
      builder: (_, setSheetState) {
        final rules = ReaderExtras.loadRules();
        void save(List<ReplaceRule> next) {
          ReaderExtras.saveRules(next);
          setSheetState(() {});
          onChanged?.call();
        }

        return SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * 0.75,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text('净化替换',
                            style: TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600)),
                      ),
                      TextButton.icon(
                        onPressed: () async {
                          final rule =
                              await _showRuleInputDialog(sheetContext);
                          if (rule != null) save([...rules, rule]);
                        },
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('加规则'),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: rules.isEmpty
                      ? const Center(
                          child: Text('还没有规则，如把广告字换成空'))
                      : ListView.builder(
                          itemCount: rules.length,
                          itemBuilder: (_, i) {
                            final rule = rules[i];
                            return ListTile(
                              title: Text(
                                  '${rule.find} → ${rule.replace.isEmpty ? '（删掉）' : rule.replace}'),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Switch(
                                    value: rule.enabled,
                                    onChanged: (v) {
                                      final next = [...rules];
                                      next[i] = ReplaceRule(
                                        find: rule.find,
                                        replace: rule.replace,
                                        enabled: v,
                                      );
                                      save(next);
                                    },
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.delete_outline),
                                    onPressed: () =>
                                        save([...rules]..removeAt(i)),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

Future<ReplaceRule?> _showRuleInputDialog(BuildContext context) async {
  final findController = TextEditingController();
  final replaceController = TextEditingController();
  final result = await showDialog<ReplaceRule>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('加净化规则'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: findController,
            autofocus: true,
            decoration: const InputDecoration(hintText: '找到的字（如广告词）'),
          ),
          TextField(
            controller: replaceController,
            decoration: const InputDecoration(hintText: '换成（留空 = 删掉）'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () {
            final find = findController.text.trim();
            if (find.isEmpty) return;
            Navigator.of(dialogContext).pop(ReplaceRule(
              find: find,
              replace: replaceController.text,
            ));
          },
          child: const Text('保存'),
        ),
      ],
    ),
  );
  findController.dispose();
  replaceController.dispose();
  return result;
}

/// 图片点开放大（本地文件或网络图，双指缩放）
Future<void> showReaderImageViewer(BuildContext context, String src) async {
  final isFile = src.startsWith('file://');
  final provider = isFile
      ? FileImage(File(Uri.parse(src).toFilePath()))
      : NetworkImage(src) as ImageProvider;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: Colors.black,
      insetPadding: EdgeInsets.zero,
      child: Stack(
        children: [
          Positioned.fill(
            child: InteractiveViewer(
              minScale: 0.5,
              maxScale: 5,
              child: Image(
                image: provider,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => const Center(
                  child: Text('图片加载失败',
                      style: TextStyle(color: Colors.white)),
                ),
              ),
            ),
          ),
          Positioned(
            top: 24,
            right: 12,
            child: IconButton(
              icon: const Icon(Icons.close, color: Colors.white),
              onPressed: () => Navigator.of(dialogContext).pop(),
            ),
          ),
        ],
      ),
    ),
  );
}

/// 选字动作行（划线/笔记/查词/复制），原版阅读底部用
class SelectionActionBar extends StatelessWidget {
  const SelectionActionBar({
    super.key,
    required this.selection,
    required this.onHighlight,
    required this.onNote,
    required this.onLookup,
    required this.onCopy,
  });

  final String selection;
  final VoidCallback onHighlight;
  final VoidCallback onNote;
  final VoidCallback onLookup;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.bgSurface,
      child: Row(
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Text(
                selection.trim(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ),
          _action(Icons.border_color_outlined, '划线', onHighlight),
          _action(Icons.note_add_outlined, '笔记', onNote),
          _action(Icons.menu_book_outlined, '查词', onLookup),
          _action(Icons.copy_outlined, '复制', onCopy),
        ],
      ),
    );
  }

  Widget _action(IconData icon, String label, VoidCallback onTap) {
    return TextButton.icon(
      onPressed: onTap,
      icon: Icon(icon, size: 18),
      label: Text(label),
    );
  }
}
