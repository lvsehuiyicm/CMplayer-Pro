import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_source_check_page.dart';
import 'package:ds_player/pages/book/book_source_login_page.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/services/book/legado_login_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书源管理：导入「阅读」书源包（本地 json / 在线链接）、
/// 按分组筛选、启停、删除。书源全部由用户自己导入，不内置。
class BookSourceManagePage extends StatefulWidget {
  const BookSourceManagePage({super.key});

  @override
  State<BookSourceManagePage> createState() => _BookSourceManagePageState();
}

class _BookSourceManagePageState extends State<BookSourceManagePage> {
  final _filter = TextEditingController();
  final _keyword = ''.obs;
  final _group = ''.obs;

  /// 多选删除（xu 2026-12-16 定）：长按一个书源进入多选，
  /// 每行前边出小方框勾选，可全选删全部
  final _selecting = false.obs;
  final _selected = <String>{}.obs;

  LegadoSourceService get _svc => LegadoSourceService.to;

  /// 启停落盘失败如实提示（内存已回滚，开关会弹回）
  void _guard(Future<void> future) {
    unawaited(future.catchError((Object e) {
      SmartDialog.showToast('保存失败：$e');
    }));
  }

  @override
  void initState() {
    super.initState();
    unawaited(_svc.ensureLoaded());
  }

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  Future<void> _importLocal() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json', 'txt'],
    );
    if (res.isEmpty) return;
    SmartDialog.showLoading(msg: '正在导入书源…');
    try {
      var added = 0;
      var updated = 0;
      for (final f in res) {
        final path = f.path;
        if (path == null) continue;
        final (a, u) = await _svc.importFile(path);
        added += a;
        updated += u;
      }
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入完成：新增 $added 个，更新 $updated 个');
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
    }
  }

  Future<void> _importLink() async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('在线导入书源'),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            hintText: '粘贴书源 json 链接（https://…）',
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
    SmartDialog.showLoading(msg: '正在下载书源…');
    try {
      final (added, updated) = await _svc.importLink(url);
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入完成：新增 $added 个，更新 $updated 个');
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
    }
  }

  void _enterSelecting(LegadoSource source) {
    _selecting.value = true;
    _selected.add(source.key);
  }

  void _exitSelecting() {
    _selecting.value = false;
    _selected.clear();
  }

  void _toggleSelected(LegadoSource source) {
    if (!_selected.remove(source.key)) _selected.add(source.key);
  }

  /// 筛选变化后已选只留可见的（审计项：多选含不可见，
  /// 删除会删掉看不见的源）
  void _pruneSelected() {
    final visibleKeys = {for (final s in _visible()) s.key};
    _selected.removeWhere((k) => !visibleKeys.contains(k));
  }

  Future<void> _removeSelected() async {
    _pruneSelected();
    final targets =
        _visible().where((s) => _selected.contains(s.key)).toList();
    if (targets.isEmpty) return;
    final all = targets.length == _svc.sources.length;
    final ok = await confirmAction(
      context,
      content: all
          ? '删除全部 ${targets.length} 个书源？删了要重新导入才能回来。'
          : '删除选中的 ${targets.length} 个书源？',
    );
    if (!ok) return;
    final removed = await _svc.removeMany(targets);
    _exitSelecting();
    SmartDialog.showToast('已删除 $removed 个书源');
  }

  Future<void> _remove(LegadoSource source) async {
    final ok = await confirmAction(
      context,
      content: '删除书源「${source.name}」？',
    );
    if (!ok) return;
    await _svc.remove(source);
    SmartDialog.showToast('已删除「${source.name}」');
  }

  List<LegadoSource> _visible() {
    final kw = _keyword.value.trim();
    final group = _group.value;
    return _svc.sources.where((s) {
      if (group.isNotEmpty &&
          !s.group.split(',').map((g) => g.trim()).contains(group)) {
        return false;
      }
      if (kw.isNotEmpty &&
          !s.name.contains(kw) &&
          !s.url.contains(kw) &&
          !s.group.contains(kw)) {
        return false;
      }
      return true;
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Obx(
      () => PopScope(
        canPop: !_selecting.value,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _exitSelecting();
        },
        child: Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        title: const Text('书源管理'),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            onSelected: (v) {
              if (v == 'enableAll') _guard(_svc.setAllEnabled(true));
              if (v == 'disableAll') {
                _guard(_svc.setAllEnabled(false));
              }
              if (v == 'enableGroup' && _group.value.isNotEmpty) {
                _guard(_svc.setGroupEnabled(_group.value, true));
              }
              if (v == 'disableGroup' && _group.value.isNotEmpty) {
                _guard(_svc.setGroupEnabled(_group.value, false));
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'enableAll', child: Text('全部启用')),
              PopupMenuItem(value: 'disableAll', child: Text('全部停用')),
              PopupMenuItem(
                  value: 'enableGroup', child: Text('启用当前分组')),
              PopupMenuItem(
                  value: 'disableGroup', child: Text('停用当前分组')),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          // 最上边两排胶囊（xu 2026-12-16）：做宽一点、字体
          // 大一号，上下两排间距缩小
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 2),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _importLocal,
                    style: FilledButton.styleFrom(
                      textStyle: const TextStyle(fontSize: 16),
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                    icon: const Icon(Icons.folder_open_outlined, size: 20),
                    label: const Text('导入本地书源'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _importLink,
                    style: OutlinedButton.styleFrom(
                      textStyle: const TextStyle(fontSize: 16),
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                    icon: const Icon(Icons.link, size: 20),
                    label: const Text('在线链接导入'),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
            child: SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () =>
                    goInstant(() => const BookSourceCheckPage()),
                style: OutlinedButton.styleFrom(
                  textStyle: const TextStyle(fontSize: 16),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
                icon: const Icon(Icons.fact_check_outlined, size: 20),
                label: const Text('书源校验（测全部源，删不可用的）'),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: ClearableTextField(
              controller: _filter,
              decoration: const InputDecoration(
                hintText: '筛选书源名称/分组/地址',
                prefixIcon: Icon(Icons.search, size: 20),
              ),
              onChanged: (v) {
                _keyword.value = v;
                _pruneSelected();
              },
            ),
          ),
          Obx(() {
            final total = _svc.sources.length;
            final enabled = _svc.enabled.length;
            final groups = _svc.groups;
            final group = _group.value;
            // 读 keyword 保证筛选变化时列表重建
            final _ = _keyword.value;
            final selecting = _selecting.value;
            final selectedCount = _selected.length;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
                  child: Text(
                    '共 $total 个书源，启用 $enabled 个 · 长按书源可多选删除',
                    style: TextStyle(fontSize: 12, color: BookTheme.text3),
                  ),
                ),
                if (selecting)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 2, 8, 2),
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.close),
                          tooltip: '退出多选',
                          onPressed: _exitSelecting,
                        ),
                        Text('已选 $selectedCount 个'),
                        const Spacer(),
                        TextButton(
                          onPressed: () {
                            final visible = _visible();
                            final allSelected = visible.isNotEmpty &&
                                visible
                                    .every((e) => _selected.contains(e.key));
                            if (allSelected) {
                              _selected.removeAll(visible.map((e) => e.key));
                            } else {
                              _selected.addAll(visible.map((e) => e.key));
                            }
                          },
                          child: const Text('全选'),
                        ),
                        TextButton(
                          onPressed: () {
                            for (final e in _visible()) {
                              _toggleSelected(e);
                            }
                          },
                          child: const Text('反选'),
                        ),
                        TextButton(
                          onPressed:
                              selectedCount == 0 ? null : _removeSelected,
                          child: const Text('删除选中'),
                        ),
                      ],
                    ),
                  ),
                if (groups.isNotEmpty)
                  SizedBox(
                    height: 42,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: groups.length + 1,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (_, i) {
                        if (i == 0) {
                          return ChoiceChip(
                            label: const Text('全部分组'),
                            selected: group.isEmpty,
                            onSelected: (_) {
                              _group.value = '';
                              _pruneSelected();
                            },
                          );
                        }
                        final g = groups[i - 1];
                        return ChoiceChip(
                          label: Text(g),
                          selected: group == g,
                          onSelected: (_) {
                            _group.value = g;
                            _pruneSelected();
                          },
                        );
                      },
                    ),
                  ),
              ],
            );
          }),
          Expanded(
            child: Obx(() {
              final loaded = _svc.loaded.value;
              _keyword.value;
              _group.value;
              final visible = _visible();
              if (!loaded) {
                return const Center(child: CircularProgressIndicator());
              }
              if (_svc.sources.isEmpty) {
                return Center(
                  child: Text('还没有书源，点上边导入书源包',
                      style: TextStyle(color: BookTheme.text3)),
                );
              }
              if (visible.isEmpty) {
                return Center(
                  child: Text('没有符合筛选的书源',
                      style: TextStyle(color: BookTheme.text3)),
                );
              }
              final selecting = _selecting.value;
              // 读选中集保证勾选变化时列表重建
              final _ = _selected.length;
              final selected = _selected.toSet();
              return ListView.builder(
                itemCount: visible.length,
                itemBuilder: (_, i) {
                  final s = visible[i];
                  final checked = selected.contains(s.key);
                  return ListTile(
                    selected: selecting && checked,
                    onLongPress: selecting ? null : () => _enterSelecting(s),
                    onTap: selecting ? () => _toggleSelected(s) : null,
                    leading: selecting
                        ? Checkbox(
                            value: checked,
                            onChanged: (_) => _toggleSelected(s),
                          )
                        : null,
                    title: Text(s.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      [
                        if (!s.isNovel) s.typeLabel,
                        if (s.group.isNotEmpty) s.group,
                        if (s.hasLogin)
                          LegadoLoginService.hasLoginState(s)
                              ? '已登录'
                              : '需登录',
                        if (s.searchable) '可搜索',
                        if (s.explorable) '可发现',
                        s.url,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: BookTheme.text3),
                    ),
                    trailing: selecting
                        ? null
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (s.hasLogin)
                                IconButton(
                                  icon: const Icon(
                                    Icons.person_outline,
                                    size: 20,
                                  ),
                                  tooltip: '登录这个书源',
                                  onPressed: () async {
                                    await goInstant(
                                      () => BookSourceLoginPage(source: s),
                                    );
                                    if (mounted) setState(() {});
                                  },
                                ),
                              Switch(
                                value: s.enabled,
                                onChanged: (v) => _guard(_svc.setEnabled(s, v)),
                              ),
                              IconButton(
                                icon:
                                    const Icon(Icons.delete_outline, size: 20),
                                onPressed: () => _remove(s),
                              ),
                            ],
                          ),
                  );
                },
              );
            }),
          ),
        ],
      ),
        ),
      ),
    );
  }
}
