import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 洛雪音源管理：导入本地 .js / 在线链接、启停、删除、重新探活。
/// 音源全部由用户自己导入，应用不内置任何音源。
class LxSourceManagePage extends StatefulWidget {
  const LxSourceManagePage({super.key});

  @override
  State<LxSourceManagePage> createState() => _LxSourceManagePageState();
}

class _LxSourceManagePageState extends State<LxSourceManagePage> {
  Future<void> _importLocal() async {
    final svc = LxSourceService.to;
    try {
      final (ok, errors) = await svc.importLocalFiles();
      if (ok == 0 && errors.isEmpty) return;
      SmartDialog.showToast(errors.isEmpty
          ? '已导入 $ok 个音源'
          : '已导入 $ok 个，失败 ${errors.length} 个：${errors.first}');
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
    }
  }

  Future<void> _importLink() async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('在线导入音源'),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            hintText: '粘贴音源 js 链接（https://…）',
          ),
          onSubmitted: (v) => Get.back<String>(result: v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back<String>(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Get.back<String>(result: controller.text.trim()),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (url == null || url.isEmpty) return;
    SmartDialog.showLoading(msg: '正在下载音源…');
    try {
      final entry = await LxSourceService.to.importFromLink(url);
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast(entry.lastError.isEmpty
          ? '已导入「${entry.name}」'
          : '已导入「${entry.name}」，但初始化未通过：${entry.lastError}');
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
    }
  }

  Future<void> _remove(LxSourceEntry entry) async {
    final ok = await confirmAction(context,
        content: '删除音源「${entry.name}」？音源文件将一并删除。');
    if (!ok) return;
    await LxSourceService.to.remove(entry);
    SmartDialog.showToast('已删除「${entry.name}」');
  }

  Future<void> _refresh(LxSourceEntry entry) async {
    SmartDialog.showLoading(msg: '正在检测音源…');
    await LxSourceService.to.refreshDeclared(entry);
    SmartDialog.dismiss(status: SmartStatus.loading);
    LxSourceEntry? fresh;
    for (final e in LxSourceService.to.sources) {
      if (e.id == entry.id) fresh = e;
    }
    SmartDialog.showToast(fresh == null || fresh.lastError.isEmpty
        ? '音源可用：${fresh?.platformSummary ?? ''}'
        : '检测未通过：${fresh.lastError}');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(title: const Text('洛雪音源')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () => unawaited(_importLocal()),
                    icon: const Icon(Icons.folder_open_rounded, size: 18),
                    label: const Text('导入本地文件'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => unawaited(_importLink()),
                    icon: const Icon(Icons.link_rounded, size: 18),
                    label: const Text('在线链接导入'),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '点音源左边圆圈选「当前使用」，播放先用它解析，'
                '失败自动换其他已启用音源；右边开关是启用/停用。',
                style: TextStyle(fontSize: 12, color: AppColors.text3),
              ),
            ),
          ),
          Obx(() {
            final cur = LxSourceService.to.current;
            // 同步段读 currentId 注册依赖（current 内部读 sources）
            final curId = LxSourceService.to.currentId.value;
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: PopupMenuButton<String>(
                tooltip: '切换当前音源',
                enabled: LxSourceService.to.sources.isNotEmpty,
                onSelected: (id) {
                  for (final e in LxSourceService.to.sources) {
                    if (e.id == id) {
                      LxSourceService.to.setCurrent(e);
                      SmartDialog.showToast('已切换当前音源：${e.name}');
                    }
                  }
                },
                itemBuilder: (_) => [
                  for (final e in LxSourceService.to.sources)
                    PopupMenuItem<String>(
                      value: e.id,
                      child: Row(
                        children: [
                          Icon(
                            LxSourceService.to.isCurrent(e)
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_unchecked_rounded,
                            size: 18,
                            color: LxSourceService.to.isCurrent(e)
                                ? AppColors.primary
                                : AppColors.text3,
                          ),
                          const SizedBox(width: 8),
                          Text(e.name),
                        ],
                      ),
                    ),
                ],
                child: Row(
                children: [
                  Icon(Icons.radio_button_checked_rounded,
                      size: 17, color: AppColors.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      cur == null
                          ? '当前使用：无（导入并启用音源后可切换）'
                          : '当前使用：${cur.name}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text1),
                    ),
                  ),
                  if (curId.isEmpty && cur != null)
                    Text('自动首选',
                        style:
                            TextStyle(fontSize: 11, color: AppColors.text3)),
                  // 下拉箭头：一看就知道能切换当前音源
                  Icon(Icons.arrow_drop_down_rounded,
                      size: 20, color: AppColors.text2),
                ],
                ),
              ),
            );
          }),
          Expanded(child: _list()),
        ],
      ),
    );
  }

  Widget _list() {
    return Obx(() {
      final svc = LxSourceService.to;
      final entries = List<LxSourceEntry>.of(svc.sources);
      final importing = svc.importing.value;
      if (entries.isEmpty) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              importing ? '正在导入…' : '还没有音源\n点上方按钮导入洛雪音源 js 文件或链接',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: AppColors.text3),
            ),
          ),
        );
      }
      return ListView.builder(
        padding: EdgeInsets.fromLTRB(
            12, 10, 12, 90 + MediaQuery.paddingOf(context).bottom),
        itemCount: entries.length,
        itemBuilder: (context, i) => _card(entries[i]),
      );
    });
  }

  Widget _card(LxSourceEntry entry) {
    final meta = [
      if (entry.version.isNotEmpty) entry.version,
      if (entry.author.isNotEmpty) entry.author,
      entry.origin == 'link' ? '在线导入' : '本地导入',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
        decoration: BoxDecoration(
          color: AppColors.bgSurface,
          borderRadius: BorderRadius.circular(12),
          border: AppColors.cardBorder,
          boxShadow: AppColors.cardShadow,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 单选当前使用：点圆圈切换（选中即启用）
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                LxSourceService.to.setCurrent(entry);
                SmartDialog.showToast('已切换当前音源：${entry.name}');
              },
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 2, 10, 8),
                child: Icon(
                  LxSourceService.to.isCurrent(entry)
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 22,
                  color: LxSourceService.to.isCurrent(entry)
                      ? AppColors.primary
                      : AppColors.text3,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: entry.enabled
                                ? AppColors.text1
                                : AppColors.text3,
                          ),
                        ),
                      ),
                      if (LxSourceService.to.isCurrent(entry)) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: AppColors.primary,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: const Text('当前使用',
                              style: TextStyle(
                                  fontSize: 10.5, color: Colors.white)),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(meta,
                      style:
                          TextStyle(fontSize: 12, color: AppColors.text2)),
                  const SizedBox(height: 3),
                  Text(
                    '支持平台：${entry.platformSummary}',
                    style: TextStyle(fontSize: 12, color: AppColors.text2),
                  ),
                  if (entry.lastError.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      entry.lastError,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style:
                          TextStyle(fontSize: 12, color: AppColors.danger),
                    ),
                  ],
                ],
              ),
            ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Switch(
                  value: entry.enabled,
                  onChanged: (v) =>
                      unawaited(LxSourceService.to.setEnabled(entry, v)),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DsFocusable(
                      showBadge: false,
                      borderRadius: 8,
                      onActivate: () => unawaited(_refresh(entry)),
                      child: IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: Icon(Icons.sync_rounded,
                            size: 19, color: AppColors.text2),
                        tooltip: '重新检测',
                        onPressed: () => unawaited(_refresh(entry)),
                      ),
                    ),
                    DsFocusable(
                      showBadge: false,
                      borderRadius: 8,
                      onActivate: () => unawaited(_remove(entry)),
                      child: IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: Icon(Icons.delete_outline_rounded,
                            size: 19, color: AppColors.text2),
                        tooltip: '删除',
                        onPressed: () => unawaited(_remove(entry)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
