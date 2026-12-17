import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;

import 'package:ds_player/pages/book/book_backup_page.dart';
import 'package:ds_player/pages/book/book_source_manage_page.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/pages/book/book_theme_page.dart';
import 'package:ds_player/pages/downloads/downloads_page.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show formatBytes;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍设置（底栏发现后边）：书源管理 + 下载管理 + 存储占用。
/// 阅读记录不在这里（xu 2026-12-15 挪到书架筛选行下边入口）。
class BookMinePage extends StatefulWidget {
  const BookMinePage({super.key});

  @override
  State<BookMinePage> createState() => _BookMinePageState();
}

class _BookMinePageState extends State<BookMinePage> {
  @override
  void initState() {
    super.initState();
    unawaited(LegadoSourceService.to.ensureLoaded());
  }

  Future<void> _showStorageStat() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('存储占用', style: TextStyle(fontSize: 25)),
        content: SizedBox(
          width: 280,
          child: FutureBuilder<(int, int)>(
            future: Future.wait([
              NovelDownloadService.shelfDiskUsage(),
              T4ImageCache.totalSize(),
            ]).then((v) => (v[0], v[1])),
            builder: (context, snap) {
              if (!snap.hasData) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                );
              }
              final (books, images) = snap.data!;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _statRow('书籍正文', books),
                  _statRow('图片缓存', images),
                  const SizedBox(height: 10),
                  TextButton.icon(
                    icon: const Icon(Icons.cleaning_services, size: 18),
                    label: const Text('清理图片缓存', style: TextStyle(fontSize: 15)),
                    onPressed: () async {
                      await T4ImageCache.clear();
                      SmartDialog.showToast('图片缓存已清理');
                      Get.back();
                    },
                  ),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: Get.back, child: const Text('关闭', style: TextStyle(fontSize: 15))),
        ],
      ),
    );
  }

  Widget _statRow(String label, int bytes) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      children: [
        Text(label, style: const TextStyle(fontSize: 14)),
        const Spacer(),
        Text(
          formatBytes(bytes),
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BookTheme.revision,
      builder: (context, _, _) => Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      body: SafeArea(bottom: false, child: Obx(() {
        final sourceCount = LegadoSourceService.to.sources.length;
        final enabledCount = LegadoSourceService.to.enabled.length;
        final packCount = LegadoSourceService.to.packs.length;
        return ListView(
          children: [
            ListTile(
              titleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text1),
              subtitleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text2),
              leading: Icon(Icons.library_books_outlined, color: BookTheme.text1),
              title: const Text('书源管理'),
              subtitle: Text(sourceCount == 0
                  ? '导入「阅读」书源包后可以搜书看书'
                  : '共 $packCount 个包，$sourceCount 个源，'
                      '启用 $enabledCount 个'),
              trailing: Icon(Icons.chevron_right, color: BookTheme.text3),
              onTap: () => goInstant(() => const BookSourceManagePage()),
            ),
            const Divider(height: 1),
            ListTile(
              titleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text1),
              subtitleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text2),
              leading: Icon(Icons.download_outlined, color: BookTheme.text1),
              title: const Text('下载管理'),
              trailing: Icon(Icons.chevron_right, color: BookTheme.text3),
              onTap: () => goInstant<void>(
                () => const DownloadsPage(),
                name: Routes.downloads,
              ),
            ),
            const Divider(height: 1),
            ListTile(
              titleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text1),
              subtitleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text2),
              leading: Icon(Icons.palette_outlined, color: BookTheme.text1),
              title: const Text('主题设置'),
              subtitle: Text('当前：${BookTheme.toneName}，背景和书脊同色调'),
              trailing: Icon(Icons.chevron_right, color: BookTheme.text3),
              onTap: () => goInstant(() => const BookThemePage()),
            ),
            const Divider(height: 1),
            ListTile(
              titleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text1),
              subtitleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text2),
              leading: Icon(Icons.backup_outlined, color: BookTheme.text1),
              title: const Text('备份与恢复'),
              subtitle: const Text('书架/进度/书签/书源/设置导出与恢复'),
              trailing: Icon(Icons.chevron_right, color: BookTheme.text3),
              onTap: () => goInstant(() => const BookBackupPage()),
            ),
            const Divider(height: 1),
            ListTile(
              titleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text1),
              subtitleTextStyle: TextStyle(fontSize: 16, color: BookTheme.text2),
              leading: Icon(Icons.storage_outlined, color: BookTheme.text1),
              title: const Text('存储占用'),
              trailing: Icon(Icons.chevron_right, color: BookTheme.text3),
              onTap: _showStorageStat,
            ),
          ],
        );
      })),
      ),
    );
  }
}
