import 'dart:async' show unawaited;
import 'dart:io' show File, FileSystemException;

import 'package:ds_player/common/widgets/dialog_actions.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_backup_service.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书源专用备份（Pro 0.0.64，xu 定）：点「书源备份」
/// 直接进这里，最上面显示默认文件夹（点那行可以改，
/// 选完存成默认文件夹），勾选要备份的书源包（默认
/// 全选）；点开始备份可以自己选文件夹，不选就备份
/// 到默认文件夹。下边恢复书源，选备份文件后合并/
/// 覆盖恢复。
class BookSourceBackupPage extends StatefulWidget {
  const BookSourceBackupPage({super.key});

  @override
  State<BookSourceBackupPage> createState() =>
      _BookSourceBackupPageState();
}

class _BookSourceBackupPageState extends State<BookSourceBackupPage> {
  final _checked = <String>{};
  bool _ready = false;
  bool _busy = false;

  LegadoSourceService get _svc => LegadoSourceService.to;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    await _svc.ensureLoaded();
    if (!mounted) return;
    setState(() {
      _checked
        ..clear()
        ..addAll(_svc.packs.map((pack) => pack.id));
      _ready = true;
    });
  }

  /// 点最上面默认文件夹那行改默认文件夹（xu 定）：
  /// 选完存成默认文件夹并显示新路径，取消不改。
  Future<void> _changeDefaultFolder() async {
    if (_busy) return;
    final picked = await PathPicker.pickDirectory();
    if (picked == null || !mounted) return;
    try {
      await LegadoSourceBackupService.rememberFolder(picked);
    } catch (e) {
      SmartDialog.showToast('默认文件夹没存上：$e');
      return;
    }
    if (!mounted) return;
    setState(() {});
    SmartDialog.showToast('默认文件夹已改成 $picked');
  }

  /// 点开始备份：可以自己选文件夹，不选就用最上面
  /// 显示的默认文件夹（xu 定）。选过的文件夹记成
  /// 新的默认文件夹，下次打开直接显示在最上面。
  Future<void> _startBackup() async {
    if (_busy) return;
    // 勾选后包被删/恢复换过：先与当前包对齐
    final liveIds = {for (final pack in _svc.packs) pack.id};
    _checked.removeWhere((id) => !liveIds.contains(id));
    if (_checked.isEmpty) {
      if (mounted) setState(() {});
      SmartDialog.showToast('先勾选要备份的书源包');
      return;
    }
    final defaultDir = LegadoSourceBackupService.defaultFolder;
    // 0=取消 1=用默认文件夹 2=自己选文件夹
    final choice = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          '备份到哪个文件夹',
          style: TextStyle(fontSize: 18),
        ),
        content: Text(
          '默认文件夹：\n$defaultDir\n\n'
          '不选就备份到默认文件夹，也可以自己选一个。',
          style: const TextStyle(fontSize: 15, height: 1.5),
        ),
        actions: [
          dialogActionRow([
            TextButton(
              onPressed: () => Get.back<int>(result: 0),
              child: const Text(
                '取消',
                style: TextStyle(fontSize: 16),
              ),
            ),
            TextButton(
              onPressed: () => Get.back<int>(result: 2),
              child: const Text(
                '选择文件夹',
                style: TextStyle(fontSize: 16),
              ),
            ),
            FilledButton(
              onPressed: () => Get.back<int>(result: 1),
              child: const Text(
                '用默认文件夹',
                style: TextStyle(fontSize: 16),
              ),
            ),
          ]),
        ],
      ),
    );
    if (choice == null || choice == 0 || !mounted) return;
    var dir = defaultDir;
    var custom = false;
    if (choice == 2) {
      final picked = await PathPicker.pickDirectory();
      if (picked == null || !mounted) return;
      dir = picked;
      custom = true;
    }
    setState(() => _busy = true);
    try {
      final file = await LegadoSourceBackupService.exportToDir(
        dir,
        Set.of(_checked),
      );
      if (custom) {
        try {
          await LegadoSourceBackupService.rememberFolder(dir);
        } catch (_) {
          // 记文件夹失败不把已写好的备份报成失败
        }
        if (mounted) setState(() {});
      }
      SmartDialog.showToast('书源已备份到 ${file.path}');
    } on FileSystemException {
      SmartDialog.showToast('这个文件夹写不进去，请重新点开始备份换个文件夹');
    } catch (e) {
      SmartDialog.showToast('备份失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 选备份文件 → 看清内容 → 合并/覆盖 → 确认恢复。
  Future<void> _restore() async {
    if (_busy) return;
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip', 'json'],
    );
    final picked = res.singleOrNull?.path;
    if (picked == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final data = await LegadoSourceBackupService.readBackupFile(
        File(picked),
      );
      final sum = LegadoSourceBackupService.summarize(data);
      if (!mounted) return;
      final replace = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text(
            '恢复书源备份',
            style: TextStyle(fontSize: 18),
          ),
          content: SingleChildScrollView(
            child: Text(
              '备份时间：${_timeText(sum.at)}\n'
            '${sum.packs} 个包 · ${sum.sources} 个书源\n'
            '包：${sum.packNames}\n'
            '登录状态 ${sum.states} 个源 · '
            '校验结果 ${sum.checks} 个源\n\n'
            '合并恢复：备份里的包整份恢复，别的包不动\n'
              '覆盖恢复：现有书源全部换成备份里的',
              style: const TextStyle(fontSize: 15, height: 1.5),
            ),
          ),
          actions: [
            dialogActionRow([
              TextButton(
                onPressed: () => Get.back<bool>(),
                child: const Text(
                  '取消',
                  style: TextStyle(fontSize: 16),
                ),
              ),
              TextButton(
                onPressed: () => Get.back<bool>(result: false),
                child: const Text(
                  '合并恢复',
                  style: TextStyle(fontSize: 16),
                ),
              ),
              FilledButton(
                onPressed: () => Get.back<bool>(result: true),
                child: const Text(
                  '覆盖恢复',
                  style: TextStyle(fontSize: 16),
                ),
              ),
            ]),
          ],
        ),
      );
      if (replace == null || !mounted) return;
      if (replace) {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text(
              '确认覆盖？',
              style: TextStyle(fontSize: 18),
            ),
            content: const Text(
              '现有书源、登录状态和校验结果会被备份替换。'
              '建议先备份一份现在的书源再覆盖。',
              style: TextStyle(fontSize: 15, height: 1.5),
            ),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Get.back<bool>(result: false),
                child: const Text(
                  '取消',
                  style: TextStyle(fontSize: 16),
                ),
              ),
              FilledButton(
                onPressed: () => Get.back<bool>(result: true),
                child: const Text(
                  '确认覆盖',
                  style: TextStyle(fontSize: 16),
                ),
              ),
            ],
          ),
        );
        if (ok != true || !mounted) return;
      }
      final (total, added, updated) =
          await LegadoSourceBackupService.restore(
        data,
        replace: replace,
      );
      if (!mounted) return;
      setState(() {
        _checked
          ..clear()
          ..addAll(_svc.packs.map((pack) => pack.id));
      });
      SmartDialog.showToast(
        '恢复完成：$total 个书源（新增 $added，更新 $updated）',
      );
    } catch (e) {
      SmartDialog.showToast('恢复失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _timeText(String raw) {
    if (raw.isEmpty) return '未知';
    final time = DateTime.tryParse(raw);
    if (time == null) return raw;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BookTheme.revision,
      builder: (context, _, _) => Scaffold(
        backgroundColor: BookTheme.scaffoldColor,
        appBar: AppBar(title: const Text('书源备份')),
        body: SafeArea(
          bottom: false,
          child: Obx(() {
            // Rx 在 Obx 同步段读，包变化列表跟着刷新
            final packs = _svc.packs;
            final loaded = _svc.loaded.value;
            return ListView(
              padding: const EdgeInsets.fromLTRB(10, 10, 10, 20),
              children: [
                // 最上面显示默认文件夹，点这行可以改（xu 定）
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(
                      '默认文件夹',
                      style: TextStyle(
                        fontSize: 16,
                        color: BookTheme.text1,
                      ),
                    ),
                    subtitle: Text(
                      '${LegadoSourceBackupService.defaultFolder}\n'
                      '点这里改默认文件夹',
                      style: TextStyle(
                        fontSize: 13,
                        color: BookTheme.text3,
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy ? null : _changeDefaultFolder,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 2, 6, 8),
                  child: Text(
                    '勾选要备份的书源包，点开始备份可以自己选文件夹，'
                    '不选就备份到默认文件夹。'
                    '备份含书源、包名、启用状态、登录状态和校验结果。',
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.5,
                      color: BookTheme.text2,
                    ),
                  ),
                ),
                if (_busy) const LinearProgressIndicator(minHeight: 2),
                Row(
                  children: [
                    TextButton(
                      onPressed: _busy || packs.isEmpty
                          ? null
                          : () => setState(() {
                                _checked
                                  ..clear()
                                  ..addAll(
                                    packs.map((pack) => pack.id),
                                  );
                              }),
                      child: const Text(
                        '全选',
                        style: TextStyle(fontSize: 15),
                      ),
                    ),
                    TextButton(
                      onPressed: _busy || packs.isEmpty
                          ? null
                          : () => setState(_checked.clear),
                      child: const Text(
                        '全不选',
                        style: TextStyle(fontSize: 15),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '已选 ${packs.where((pack) => _checked.contains(pack.id)).length} 个包 · '
                      '${_selectedCount(packs)} 个源',
                      style: TextStyle(
                        fontSize: 13,
                        color: BookTheme.text3,
                      ),
                    ),
                  ],
                ),
                if (!loaded || !_ready)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 28),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (packs.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Center(
                      child: Text(
                        '还没有书源包，可以在下边从备份恢复',
                        style: TextStyle(
                          fontSize: 15,
                          color: BookTheme.text3,
                        ),
                      ),
                    ),
                  )
                else
                  for (final pack in packs) _packTile(pack),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed:
                        _busy || _checked.isEmpty ? null : _startBackup,
                    style: FilledButton.styleFrom(
                      textStyle: const TextStyle(fontSize: 15),
                      padding:
                          const EdgeInsets.symmetric(vertical: 14),
                    ),
                    icon: const Icon(Icons.backup_outlined, size: 20),
                    label: const Text('开始备份'),
                  ),
                ),
                const SizedBox(height: 26),
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                  child: Text(
                    '恢复书源',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      color: BookTheme.text1,
                    ),
                  ),
                ),
                Card(
                  margin: EdgeInsets.zero,
                  child: ListTile(
                    leading: const Icon(Icons.restore_outlined),
                    title: Text(
                      '从备份文件恢复',
                      style: TextStyle(
                        fontSize: 16,
                        color: BookTheme.text1,
                      ),
                    ),
                    subtitle: Text(
                      '选书源备份文件，合并或覆盖恢复',
                      style: TextStyle(
                        fontSize: 13,
                        color: BookTheme.text3,
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy ? null : _restore,
                  ),
                ),
              ],
            );
          }),
        ),
      ),
    );
  }

  int _selectedCount(List<LegadoSourcePack> packs) => packs
      .where((pack) => _checked.contains(pack.id))
      .fold<int>(0, (sum, pack) => sum + pack.total);

  Widget _packTile(LegadoSourcePack pack) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: CheckboxListTile(
        controlAffinity: ListTileControlAffinity.leading,
        value: _checked.contains(pack.id),
        onChanged: _busy
            ? null
            : (value) => setState(() {
                  if (value == true) {
                    _checked.add(pack.id);
                  } else {
                    _checked.remove(pack.id);
                  }
                }),
        title: Text(
          pack.name,
          style: TextStyle(fontSize: 15, color: BookTheme.text1),
        ),
        subtitle: Text(
          '${pack.total} 个书源 · 启用 ${pack.effectiveCount} 个'
          '${pack.packEnabled ? '' : ' · 整包已停用'}',
          style: TextStyle(fontSize: 13, color: BookTheme.text3),
        ),
      ),
    );
  }
}
