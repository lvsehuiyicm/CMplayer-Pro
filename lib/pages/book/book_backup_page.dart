import 'dart:io' show Directory, File;

import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/book_backup_service.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:share_plus/share_plus.dart';

/// 书籍备份与恢复（Pro 0.0.31）：导出备份包到自选文件夹或分享，
/// 从备份文件恢复（合并/覆盖二选一，先看清内容再确认）。
class BookBackupPage extends StatefulWidget {
  const BookBackupPage({super.key});

  @override
  State<BookBackupPage> createState() => _BookBackupPageState();
}

class _BookBackupPageState extends State<BookBackupPage> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      SmartDialog.showToast('失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 导出到自选文件夹
  Future<void> _exportToFolder() => _run(() async {
        final dir = await PathPicker.pickDirectory();
        if (dir == null) return;
        final file = await BookBackupService.exportToDir(dir);
        SmartDialog.showToast('已备份到 ${file.path}');
      });

  /// 导出并分享（发微信/存网盘等）
  Future<void> _exportShare() => _run(() async {
        final tmpDir = path.join(appSupportDirPath, 'book_backup_tmp');
        // 分享临时目录只留本次：旧备份 zip 清掉不累积
        try {
          final d = Directory(tmpDir);
          if (d.existsSync()) {
            for (final e in d.listSync()) {
              if (e is File &&
                  path.basename(e.path).startsWith('cmplayer-pro-books-')) {
                await e.delete();
              }
            }
          }
        } catch (_) {}
        final file = await BookBackupService.exportToDir(tmpDir);
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path)],
            subject: 'CMplayer Pro 书籍备份',
          ),
        );
      });

  /// 选备份文件 → 看清内容 → 选合并/覆盖 → 确认恢复
  Future<void> _restore() => _run(() async {
        final res = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['zip', 'json'],
        );
        final picked = res.singleOrNull?.path;
        if (picked == null) return;
        final data = await BookBackupService.readBackupFile(File(picked));
        final sum = BookBackupService.summarize(data);
        if (!mounted) return;
        final replace = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('恢复书籍备份'),
            content: Text(
              '备份时间：${sum.at.isEmpty ? '未知' : sum.at}\n'
              '书架 ${sum.books} 本 · 书源 ${sum.sources} 个\n'
              '书签 ${sum.bookmarks} 条 · 划线笔记 ${sum.annotations} 条\n\n'
              '合并：和现有书架并在一起，进度取更新的一边\n'
              '覆盖：清掉现有书架记录和书源，换成备份里的\n'
              '（已下载正文文件两种都不删）',
            ),
            actions: [
              TextButton(
                onPressed: Get.back,
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Get.back(result: false),
                child: const Text('合并恢复'),
              ),
              TextButton(
                onPressed: () => Get.back(result: true),
                child: const Text('覆盖恢复'),
              ),
            ],
          ),
        );
        if (replace == null) return;
        if (replace && mounted) {
          final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('确认覆盖？'),
              content: const Text(
                '现有书架记录和书源会被备份替换（正文文件不删）。'
                '建议先导出一份当前备份再覆盖。',
              ),
              actions: [
                TextButton(
                  autofocus: true,
                  onPressed: () => Get.back(result: false),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: () => Get.back(result: true),
                  child: const Text('确认覆盖'),
                ),
              ],
            ),
          );
          if (ok != true) return;
        }
        final (books, sources) =
            await BookBackupService.restore(data, replace: replace);
        SmartDialog.showToast('恢复完成：书架 $books 本，书源 $sources 个');
      });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BookTheme.revision,
      builder: (context, _, _) => Scaffold(
        backgroundColor: BookTheme.scaffoldColor,
        appBar: AppBar(title: const Text('备份与恢复')),
        body: SafeArea(
          bottom: false,
          child: ListView(
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
                child: Text(
                  '备份包含：书架、阅读进度与记录、书签、划线笔记、'
                  '每本书的字体、书源、阅读设置。\n'
                  '不含书籍正文文件：换手机恢复后，在线书重新下载、'
                  '本地书重新导入文件夹，进度和书签都接得上。',
                  style: TextStyle(fontSize: 13, height: 1.5),
                ),
              ),
              if (_busy) const LinearProgressIndicator(minHeight: 2),
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: const Text('导出备份到文件夹'),
                subtitle: const Text('自己选保存位置'),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy ? null : _exportToFolder,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.ios_share),
                title: const Text('导出并分享'),
                subtitle: const Text('发给自己或存到网盘'),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy ? null : _exportShare,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.restore_outlined),
                title: const Text('从备份文件恢复'),
                subtitle: const Text('选备份包，合并或覆盖二选一'),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy ? null : _restore,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
