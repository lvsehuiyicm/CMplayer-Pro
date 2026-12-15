import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/media/txt_export.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 下载管理页（docs/reader/READER-DESIGN.md §八 P2）：任务进度/暂停/继续/删除 +
/// 逐章状态展开（成功/失败/待下三态）+ 失败章一键重试 + 速度/剩余估算。
/// 队列逻辑在 NovelDownloadService（页面纯渲染 Rx 状态）。
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  bool _moving = false;

  Future<void> _changeBookDir() async {
    final dir = await PathPicker.pickDirectory();
    if (dir == null) return;
    await _moveBookDir(dir);
  }

  Future<void> _moveBookDir(String dir) async {
    if (_moving) return;
    setState(() => _moving = true);
    try {
      await NovelDownloadService.to.changeDownloadRoot(dir);
      SmartDialog.showToast(
        dir.isEmpty ? '已恢复默认下载目录' : '下载目录已改，已有书籍一并搬过去',
      );
    } catch (e) {
      SmartDialog.showToast('改目录失败：$e');
    } finally {
      if (mounted) setState(() => _moving = false);
    }
  }

  Future<void> _changeMusicDir() async {
    final dir = await PathPicker.pickDirectory();
    if (dir == null) return;
    await LocalMusicService.to.setMainDir(dir);
    SmartDialog.showToast('音乐下载目录已改，新下载落新目录');
  }

  /// 下载地址管理卡：书籍/音乐下载目录在哪、改到哪，一处管清
  Widget _dirCard() {
    final bookDir = NovelDownloadService.downloadRootPath;
    final custom = NovelDownloadService.hasCustomDownloadDir;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '下载地址管理',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          Text(
            '书籍下载目录${custom ? '' : '（默认）'}',
            style: TextStyle(fontSize: 12, color: AppColors.text2),
          ),
          SelectableText(bookDir, style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 4),
          Row(
            children: [
              TextButton.icon(
                icon: const Icon(Icons.folder_open_outlined, size: 18),
                label: Text(_moving ? '搬移中…' : '更改目录'),
                onPressed: _moving ? null : _changeBookDir,
              ),
              if (custom)
                TextButton(
                  onPressed: _moving ? null : () => _moveBookDir(''),
                  child: const Text('恢复默认'),
                ),
            ],
          ),
          Text(
            '改目录会把已下载的书一并搬过去；每本书一个文件夹，'
            '正文、书签、划线都在里面。',
            style: TextStyle(fontSize: 11, color: AppColors.text3),
          ),
          const Divider(height: 20),
          Text(
            '音乐下载目录',
            style: TextStyle(fontSize: 12, color: AppColors.text2),
          ),
          Obx(() {
            final musicDir = LocalMusicService.to.dir.value;
            return SelectableText(
              musicDir.isEmpty ? '（未就绪）' : musicDir,
              style: const TextStyle(fontSize: 12),
            );
          }),
          TextButton.icon(
            icon: const Icon(Icons.folder_open_outlined, size: 18),
            label: const Text('更改目录'),
            onPressed: _changeMusicDir,
          ),
          Text(
            '音乐改目录只影响新下载，已下载的歌登记保留、照样能播。',
            style: TextStyle(fontSize: 11, color: AppColors.text3),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final service = NovelDownloadService.to;
    // 底部垫系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 全仓排查）
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      appBar: AppBar(title: const Text('下载管理')),
      body: Obx(() {
        final tasks = service.items.values.toList()
          ..sort((a, b) => b.shelfTime.compareTo(a.shelfTime));
        return ListView.separated(
          padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + safeBottom),
          itemCount: tasks.length + 1,
          separatorBuilder: (_, _) => const SizedBox(height: 8),
          itemBuilder: (context, i) {
            if (i == 0) {
              return Column(
                children: [
                  _dirCard(),
                  if (tasks.isEmpty)
                    const Padding(
                      padding: EdgeInsets.only(top: 24),
                      child: EmptyState('暂无下载任务'),
                    ),
                ],
              );
            }
            return _TaskCard(item: tasks[i - 1], service: service);
          },
        );
      }),
    );
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({required this.item, required this.service});

  final NovelShelfItem item;
  final NovelDownloadService service;

  @override
  Widget build(BuildContext context) {
    // 进度分母 = 参与下载的章数（排除未勾选），有活干才算进行中
    final selected = item.chapterStatus
        .where((s) => s != ChapterStatus.excluded)
        .length;
    final total = selected == 0 ? 1 : selected;
    final progress = (item.doneCount / total).clamp(0.0, 1.0);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border.withValues(alpha: 0.5)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 52,
                  height: 70,
                  child: item.vodPic.isEmpty
                      ? ColoredBox(
                          color: AppColors.bgHover,
                          child: const Icon(Icons.menu_book_outlined, size: 22),
                        )
                      : T4Image(item.vodPic, fit: BoxFit.cover),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.vodName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${item.doneCount} / $total 章 · ${_statusLabel()}'
                      '${item.failedCount > 0 ? '（失败 ${item.failedCount}）' : ''}',
                      style: TextStyle(fontSize: 12, color: AppColors.text2),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '来源：${NovelDownloadService.sourceAddressOf(item)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: AppColors.text3),
                    ),
                    Text(
                      '保存：${NovelDownloadService.bookDir(item.key).path}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: AppColors.text3),
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(3),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 4,
                        backgroundColor: AppColors.bgHover,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          AppColors.primary,
                        ),
                      ),
                    ),
                    // 速度/剩余估算（下载中且速度样本足够）
                    if (item.status == 'downloading')
                      Obx(() {
                        final speed = service.speedLabel(item.key);
                        final eta = service.etaLabel(item.key);
                        if (speed == null) return const SizedBox.shrink();
                        return Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            eta == null ? speed : '$speed · $eta',
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.text3,
                            ),
                          ),
                        );
                      }),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _actions(context),
              // 导出 TXT（有已下章节即可导；BOOKSHELF-DESIGN §3.2）
              if (item.doneCount > 0)
                IconButton(
                  tooltip: '导出 TXT',
                  icon: const Icon(Icons.ios_share),
                  onPressed: () => TxtExporter.export(item),
                ),
            ],
          ),
          _ChapterStatusList(item: item),
        ],
      ),
    );
  }

  /// 操作：下载中=暂停/展开；暂停/失败=继续；partial/失败=重试失败章；删除
  Widget _actions(BuildContext context) {
    return Column(
      children: [
        if (item.status == 'downloading' || item.status == 'paused')
          IconButton(
            tooltip: item.status == 'downloading' ? '暂停' : '继续',
            icon: Icon(
              item.status == 'downloading'
                  ? Icons.pause_circle_outline
                  : Icons.play_circle_outline,
            ),
            onPressed: () => item.status == 'downloading'
                ? service.pause(item.key)
                : service.resume(item.key),
          ),
        if (item.failedCount > 0)
          IconButton(
            tooltip: '重试失败章',
            icon: const Icon(Icons.refresh),
            onPressed: () {
              service.retryFailed(item.key);
              SmartDialog.showToast('已重新入队 ${item.failedCount} 个失败章');
            },
          ),
        IconButton(
          tooltip: '删除',
          icon: Icon(Icons.delete_outline, color: AppColors.danger),
          onPressed: () async {
            final ok = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('删除这本书？'),
                content: Text('将删除《${item.vodName}》的下载记录与已下载正文'),
                actions: [
                  TextButton(
                    autofocus: true,
                    onPressed: () => Get.back(result: false),
                    child: const Text('取消'),
                  ),
                  TextButton(
                    onPressed: () => Get.back(result: true),
                    child: const Text('删除'),
                  ),
                ],
              ),
            );
            if (ok == true) {
              await service.remove(item.key);
              SmartDialog.showToast('已删除');
            }
          },
        ),
      ],
    );
  }

  String _statusLabel() => switch (item.status) {
    'downloading' => '下载中',
    'paused' => '已暂停',
    'done' => '已完成',
    'partial' => '部分失败',
    'failed' => '失败',
    _ => item.status,
  };
}

/// 逐章状态展开列表（点标题行展开/收起；3700 章级 builder 懒加载）
class _ChapterStatusList extends StatefulWidget {
  const _ChapterStatusList({required this.item});

  final NovelShelfItem item;

  @override
  State<_ChapterStatusList> createState() => _ChapterStatusListState();
}

class _ChapterStatusListState extends State<_ChapterStatusList> {
  bool _expanded = false;

  /// 章节名只读一次（itemBuilder 内逐行读文件会放大成 O(n) 次 IO）
  late final List<String> _names = NovelDownloadService.loadChapterNames(
    widget.item.key,
  );

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    if (item.chapterStatus.isEmpty) return const SizedBox.shrink();
    return Column(
      children: [
        // TV：章节状态展开钮（DsFocusBox 补焦点视觉，二期）
        DsFocusBox(
          onActivate: () => setState(() => _expanded = !_expanded),
          child: InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    _expanded ? '收起章节状态' : '查看章节状态',
                    style: TextStyle(fontSize: 12, color: AppColors.text2),
                  ),
                  Icon(
                    _expanded
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    size: 16,
                    color: AppColors.text2,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_expanded)
          SizedBox(
            height: 220,
            child: ListView.builder(
              itemExtent: 32,
              padding: const EdgeInsets.only(top: 4),
              itemCount: item.chapterStatus.length,
              itemBuilder: (context, i) {
                final status = item.chapterStatus[i];
                return Row(
                  children: [
                    SizedBox(
                      width: 44,
                      child: Text(
                        '${i + 1}',
                        style: TextStyle(fontSize: 11, color: AppColors.text2),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        _names.elementAtOrNull(i) ?? '（章名缺失）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    _statusChip(status),
                  ],
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _statusChip(int status) => switch (status) {
    ChapterStatus.done => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.check, size: 14, color: AppColors.primary),
        const SizedBox(width: 2),
        Text('已下', style: TextStyle(fontSize: 11, color: AppColors.primary)),
      ],
    ),
    ChapterStatus.failed => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.error_outline, size: 14, color: AppColors.danger),
        const SizedBox(width: 2),
        Text('失败', style: TextStyle(fontSize: 11, color: AppColors.danger)),
      ],
    ),
    ChapterStatus.excluded => Text(
      '未选',
      style: TextStyle(fontSize: 11, color: AppColors.text3),
    ),
    _ => Text('待下', style: TextStyle(fontSize: 11, color: AppColors.text2)),
  };
}
