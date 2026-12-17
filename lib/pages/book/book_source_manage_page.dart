import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_source_backup_page.dart';
import 'package:ds_player/pages/book/book_source_check_page.dart';
import 'package:ds_player/pages/book/book_source_login_page.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/services/book/legado_login_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书源管理（0.0.52 书源包，xu 定）：导入哪个文件就是
/// 哪个包，先列包、点哪个包只看那个包的源，不混在一起。
/// 包可整包开关/改名/校验/删除；包内搜索/类型/分组筛选、
/// 启停、登录、长按多选删除。旧源进「以前导入的（未分组）」。
/// 字体（xu 2026-12-17）：最上面两个导入胶囊小一号（15），
/// 面板其余字体大一号。
class BookSourceManagePage extends StatefulWidget {
  const BookSourceManagePage({super.key});

  @override
  State<BookSourceManagePage> createState() => _BookSourceManagePageState();
}

class _BookSourceManagePageState extends State<BookSourceManagePage> {
  final _filter = TextEditingController();
  final _keyword = ''.obs;
  final _group = ''.obs;
  final _type = Rxn<int>();

  /// 当前打开的包 id；null = 包列表
  final _openPackId = RxnString();

  /// 多选删除（xu 2026-12-16 定）：长按一个书源进入多选
  final _selecting = false.obs;
  final _selected = <String>{}.obs;

  LegadoSourceService get _svc => LegadoSourceService.to;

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

  void _openPack(String packId) {
    _openPackId.value = packId;
    _filter.clear();
    _keyword.value = '';
    _group.value = '';
    _type.value = null;
    _exitSelecting();
  }

  void _closePack() {
    _openPackId.value = null;
    _filter.clear();
    _keyword.value = '';
    _group.value = '';
    _type.value = null;
    _exitSelecting();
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
        // 每个文件单独成包，包名=文件名
        final (a, u) = await _svc.importFile(path, displayName: f.name);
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
        title: const Text('在线导入书源', style: TextStyle(fontSize: 22)),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          style: const TextStyle(fontSize: 18),
          decoration: const InputDecoration(
            hintText: '粘贴书源 json 链接（https://…）',
            hintStyle: TextStyle(fontSize: 18),
          ),
          onSubmitted: (v) => Get.back<String>(result: v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back<String>(),
            child: const Text('取消', style: TextStyle(fontSize: 16)),
          ),
          FilledButton(
            onPressed: () =>
                Get.back<String>(result: controller.text.trim()),
            child: const Text('导入', style: TextStyle(fontSize: 16)),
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


  /// 点「书源校验」先选包（xu 2026-12-17 定）：列全部
  /// 书源包可勾选、全选/全不选，开始后只校验选中包的源。
  Future<void> _pickCheckPacks(List<LegadoSourcePack> packs) async {
    if (packs.isEmpty) {
      SmartDialog.showToast('还没有书源，先导入书源包');
      return;
    }
    final checked = {for (final pack in packs) pack.id};
    final picked = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final count = packs
              .where((pack) => checked.contains(pack.id))
              .fold<int>(0, (sum, pack) => sum + pack.total);
          return AlertDialog(
            title: const Text('选择要校验的书源包',
                style: TextStyle(fontSize: 18)),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      TextButton(
                        onPressed: () => setLocal(() {
                          checked
                            ..clear()
                            ..addAll(packs.map((pack) => pack.id));
                        }),
                        child: const Text('全选',
                            style: TextStyle(fontSize: 15)),
                      ),
                      TextButton(
                        onPressed: () =>
                            setLocal(checked.clear),
                        child: const Text('全不选',
                            style: TextStyle(fontSize: 15)),
                      ),
                      const Spacer(),
                      Text('已选 ${checked.length} 个包 · $count 个源',
                          style: TextStyle(
                              fontSize: 13, color: BookTheme.text3)),
                    ],
                  ),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: packs.length,
                      itemBuilder: (_, i) {
                        final pack = packs[i];
                        return CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity:
                              ListTileControlAffinity.leading,
                          value: checked.contains(pack.id),
                          onChanged: (v) => setLocal(() {
                            if (v == true) {
                              checked.add(pack.id);
                            } else {
                              checked.remove(pack.id);
                            }
                          }),
                          title: Text(pack.name,
                              style: TextStyle(
                                  fontSize: 15,
                                  color: BookTheme.text1)),
                          subtitle: Text('${pack.total} 个书源',
                              style: TextStyle(
                                  fontSize: 13,
                                  color: BookTheme.text3)),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Get.back<List<String>>(),
                child:
                    const Text('取消', style: TextStyle(fontSize: 16)),
              ),
              FilledButton(
                onPressed: checked.isEmpty
                    ? null
                    : () => Get.back<List<String>>(
                          result: [
                            for (final pack in packs)
                              if (checked.contains(pack.id)) pack.id,
                          ],
                        ),
                child: const Text('开始校验',
                    style: TextStyle(fontSize: 16)),
              ),
            ],
          );
        },
      ),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final names = [
      for (final pack in packs)
        if (picked.contains(pack.id)) pack.name,
    ];
    goInstant(
      () => BookSourceCheckPage(
        packIds: picked,
        packName: names.length == 1 ? names.first : '${names.length} 个包',
      ),
    );
  }

  Future<void> _renamePack(LegadoSourcePack pack) async {
    final controller = TextEditingController(text: pack.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('改书源包名字', style: TextStyle(fontSize: 22)),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(fontSize: 18),
          decoration: const InputDecoration(
            hintText: '输入新名字',
            hintStyle: TextStyle(fontSize: 18),
          ),
          onSubmitted: (v) => Get.back<String>(result: v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back<String>(),
            child: const Text('取消', style: TextStyle(fontSize: 16)),
          ),
          FilledButton(
            onPressed: () =>
                Get.back<String>(result: controller.text.trim()),
            child: const Text('保存', style: TextStyle(fontSize: 16)),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty || name == pack.name) return;
    try {
      await _svc.renamePack(pack.id, name);
      SmartDialog.showToast('已改名为「$name」');
    } catch (e) {
      SmartDialog.showToast('$e');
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

  void _pruneSelected() {
    final visibleKeys = {for (final s in _visible()) s.key};
    _selected.removeWhere((k) => !visibleKeys.contains(k));
  }

  Future<void> _removeSelected() async {
    _pruneSelected();
    final targets =
        _visible().where((s) => _selected.contains(s.key)).toList();
    if (targets.isEmpty) return;
    final ok = await confirmAction(
      context,
      content: '删除选中的 ${targets.length} 个书源？',
    );
    if (!ok) return;
    final removed = await _svc.removeMany(targets);
    _exitSelecting();
    SmartDialog.showToast('已删除 $removed 个书源');
    _closeIfPackGone();
  }

  Future<void> _remove(LegadoSource source) async {
    final ok = await confirmAction(
      context,
      content: '删除书源「${source.name}」？',
    );
    if (!ok) return;
    await _svc.remove(source);
    SmartDialog.showToast('已删除「${source.name}」');
    _closeIfPackGone();
  }

  Future<void> _removePack(LegadoSourcePack pack) async {
    final ok = await confirmAction(
      context,
      content: '删除整个书源包「${pack.name}」共 ${pack.total} 个书源？'
          '删了要重新导入才能回来。',
    );
    if (!ok) return;
    final removed = await _svc.removePack(pack.id);
    _closePack();
    SmartDialog.showToast('已删除「${pack.name}」$removed 个书源');
  }

  void _closeIfPackGone() {
    final id = _openPackId.value;
    if (id != null && _svc.packById(id) == null) _closePack();
  }

  List<LegadoSource> _visible() {
    final packId = _openPackId.value;
    if (packId == null) return const [];
    final kw = _keyword.value.trim();
    final group = _group.value;
    final type = _type.value;
    return _svc.sourcesInPack(packId).where((s) {
      if (type != null && s.type != type) return false;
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

  static const _packColors = [
    Color(0xFF16A35A),
    Color(0xFFF58C1E),
    Color(0xFF466EE6),
    Color(0xFF9650C8),
    Color(0xFF0E9594),
    Color(0xFFD64570),
  ];

  Color _packColor(LegadoSourcePack pack, int index) =>
      pack.id.isEmpty
          ? const Color(0xFF969696)
          : _packColors[index % _packColors.length];

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      // 同步段读全部 Rx 注册依赖
      final loaded = _svc.loaded.value;
      final packs = _svc.packs;
      final openId = _openPackId.value;
      final selecting = _selecting.value;
      _keyword.value;
      _group.value;
      _type.value;
      _selected.length;
      final openPack =
          openId == null ? null : _svc.packById(openId);
      return PopScope(
        canPop: !selecting && openPack == null,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (selecting) {
            _exitSelecting();
          } else {
            _closePack();
          }
        },
        child: Scaffold(
          backgroundColor: BookTheme.scaffoldColor,
          appBar: AppBar(
            leading: openPack == null
                ? null
                : IconButton(
                    icon: const Icon(Icons.arrow_back),
                    onPressed: selecting ? _exitSelecting : _closePack,
                  ),
            title: Text(
              openPack?.name ?? '书源管理',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              // 包名原样显示、字小一点尽量一行放全
              style: TextStyle(fontSize: openPack == null ? 22 : 14),
            ),
            actions: [
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert),
                onSelected: (v) {
                  if (v == 'enableAll') _guard(_svc.setAllEnabled(true));
                  if (v == 'disableAll') {
                    _guard(_svc.setAllEnabled(false));
                  }
                  if (openPack != null && v == 'enablePackSources') {
                    _guard(
                        _svc.setPackSourcesEnabled(openPack.id, true));
                  }
                  if (openPack != null && v == 'disablePackSources') {
                    _guard(
                        _svc.setPackSourcesEnabled(openPack.id, false));
                  }
                  if (openPack != null &&
                      v == 'enableGroup' &&
                      _group.value.isNotEmpty) {
                    _guard(_svc.setGroupEnabled(_group.value, true,
                        packId: openPack.id));
                  }
                  if (openPack != null &&
                      v == 'disableGroup' &&
                      _group.value.isNotEmpty) {
                    _guard(_svc.setGroupEnabled(_group.value, false,
                        packId: openPack.id));
                  }
                  if (openPack != null && v == 'renamePack') {
                    unawaited(_renamePack(openPack));
                  }
                },
                itemBuilder: (_) => [
                  if (openPack == null) ...[
                    const PopupMenuItem(
                      value: 'enableAll',
                      child:
                          Text('全部启用', style: TextStyle(fontSize: 16)),
                    ),
                    const PopupMenuItem(
                      value: 'disableAll',
                      child:
                          Text('全部停用', style: TextStyle(fontSize: 16)),
                    ),
                  ] else ...[
                    const PopupMenuItem(
                      value: 'enablePackSources',
                      child: Text('启用本包全部源',
                          style: TextStyle(fontSize: 14)),
                    ),
                    const PopupMenuItem(
                      value: 'disablePackSources',
                      child: Text('停用本包全部源',
                          style: TextStyle(fontSize: 14)),
                    ),
                    const PopupMenuItem(
                      value: 'enableGroup',
                      child: Text('启用当前分组',
                          style: TextStyle(fontSize: 14)),
                    ),
                    const PopupMenuItem(
                      value: 'disableGroup',
                      child: Text('停用当前分组',
                          style: TextStyle(fontSize: 14)),
                    ),
                    const PopupMenuItem(
                      value: 'renamePack',
                      child: Text('改包名字',
                          style: TextStyle(fontSize: 14)),
                    ),
                  ],
                ],
              ),
            ],
          ),
          body: !loaded
              ? const Center(child: CircularProgressIndicator())
              : openPack == null
                  ? _packList(packs)
                  : _packDetail(openPack),
        ),
      );
    });
  }

  /// 包列表：导入胶囊 + 校验全部 + 包卡片
  Widget _packList(List<LegadoSourcePack> packs) {
    final total = _svc.sources.length;
    final enabled = _svc.enabled.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 2),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _importLocal,
                  style: FilledButton.styleFrom(
                    // 最上面两个胶囊小一号（xu 定）
                    textStyle: const TextStyle(fontSize: 14),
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
                    textStyle: const TextStyle(fontSize: 14),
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
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => unawaited(_pickCheckPacks(packs)),
                  style: OutlinedButton.styleFrom(
                    // 与上边导入胶囊一样大（xu 2026-12-17 定）
                    textStyle: const TextStyle(fontSize: 14),
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  icon: const Icon(Icons.fact_check_outlined, size: 20),
                  label: const Text('书源校验'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  // 书源备份在校验旁边，一行两个等宽胶囊（xu 定）；
                  // 点进去直接勾选包，开始备份时才选文件夹
                  onPressed: () => goInstant(
                    () => const BookSourceBackupPage(),
                  ),
                  style: OutlinedButton.styleFrom(
                    textStyle: const TextStyle(fontSize: 14),
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  icon: const Icon(Icons.backup_outlined, size: 20),
                  label: const Text('书源备份'),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
          child: Text(
            '已导入的书源包',
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: BookTheme.text1,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
          child: Text(
            '共 ${packs.length} 个包，$total 个书源，启用 $enabled 个',
            style: TextStyle(fontSize: 14, color: BookTheme.text3),
          ),
        ),
        Expanded(
          child: packs.isEmpty
              ? Center(
                  child: Text(
                    '还没有书源，点上边导入书源包',
                    style:
                        TextStyle(fontSize: 16, color: BookTheme.text3),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(10, 2, 10, 16),
                  itemCount: packs.length,
                  itemBuilder: (_, i) {
                    final pack = packs[i];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: InkWell(
                        onTap: () => _openPack(pack.id),
                        onLongPress: () => unawaited(_renamePack(pack)),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 44,
                                height: 44,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: _packColor(pack, i),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: const Text(
                                  '包',
                                  style: TextStyle(
                                    fontSize: 19,
                                    color: Color(0xFFFFFFFF),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    // 名字原样占一整行、字体小一点，
                                    // 一行放不下自动换行显示全
                                    // （xu 2026-12-17 纠正：不去
                                    // bookSource_ 前头）
                                    Text(
                                      pack.name,
                                      softWrap: true,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: BookTheme.text1,
                                      ),
                                    ),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            pack.packEnabled
                                                ? '${pack.total} 个 · '
                                                    '启用 ${pack.enabledCount} 个'
                                                : '${pack.total} 个 · 整包已停用',
                                            maxLines: 1,
                                            overflow:
                                                TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 14,
                                              color: BookTheme.text3,
                                            ),
                                          ),
                                        ),
                                        IconButton(
                                          icon: const Icon(
                                              Icons.edit_outlined,
                                              size: 20),
                                          tooltip: '改包名字',
                                          onPressed: () => unawaited(
                                              _renamePack(pack)),
                                        ),
                                        BookSmallSwitch(
                                          value: pack.packEnabled,
                                          onChanged: (v) => _guard(
                                              _svc.setPackEnabled(
                                                  pack.id, v)),
                                        ),
                                        Icon(
                                          Icons.chevron_right,
                                          color: BookTheme.text3,
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  /// 包内：只看这个包的源
  Widget _packDetail(LegadoSourcePack pack) {
    final visible = _visible();
    final groups = _svc.groupsInPack(pack.id);
    final types = <int>{for (final s in pack.sources) s.type}.toList()
      ..sort();
    final selecting = _selecting.value;
    final selectedCount = _selected.length;
    final selected = _selected.toSet();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 16, 0),
          child: TextButton.icon(
            onPressed: _closePack,
            icon: const Icon(Icons.chevron_left, size: 20),
            label: const Text(
              '返回书源包',
              style: TextStyle(fontSize: 14),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: ClearableTextField(
            controller: _filter,
            style: const TextStyle(fontSize: 15),
            decoration: const InputDecoration(
              hintText: '搜索这个包里的书源',
              hintStyle: TextStyle(fontSize: 15),
              prefixIcon: Icon(Icons.search, size: 20),
            ),
            onChanged: (v) {
              _keyword.value = v;
              _pruneSelected();
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
          child: Text(
            '本包共 ${pack.total} 个书源，启用 ${pack.enabledCount} 个'
            '${pack.packEnabled ? '' : '（整包已停用）'}'
            ' · 长按书源可多选删除',
            style: TextStyle(fontSize: 13, color: BookTheme.text3),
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
                Text('已选 $selectedCount 个',
                    style: const TextStyle(fontSize: 14)),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    final allSelected = visible.isNotEmpty &&
                        visible.every((e) => _selected.contains(e.key));
                    if (allSelected) {
                      _selected.removeAll(visible.map((e) => e.key));
                    } else {
                      _selected.addAll(visible.map((e) => e.key));
                    }
                  },
                  child: const Text('全选',
                      style: TextStyle(fontSize: 14)),
                ),
                TextButton(
                  onPressed: () {
                    for (final e in visible) {
                      _toggleSelected(e);
                    }
                  },
                  child: const Text('反选',
                      style: TextStyle(fontSize: 14)),
                ),
                TextButton(
                  onPressed: selectedCount == 0 ? null : _removeSelected,
                  child: const Text('删除选中',
                      style: TextStyle(fontSize: 14)),
                ),
              ],
            ),
          ),
        if (types.length > 1)
          SizedBox(
            height: 44,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: types.length + 1,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                if (i == 0) {
                  return ChoiceChip(
                    label: const Text('全部',
                        style: TextStyle(fontSize: 14)),
                    selected: _type.value == null,
                    onSelected: (_) {
                      _type.value = null;
                      _pruneSelected();
                    },
                  );
                }
                final t = types[i - 1];
                final label = switch (t) {
                  1 => '音频',
                  2 => '漫画',
                  3 => '文件',
                  4 => '视频',
                  _ => '小说',
                };
                return ChoiceChip(
                  label: Text(label, style: const TextStyle(fontSize: 14)),
                  selected: _type.value == t,
                  onSelected: (_) {
                    _type.value = t;
                    _pruneSelected();
                  },
                );
              },
            ),
          ),
        if (groups.isNotEmpty)
          SizedBox(
            height: 44,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: groups.length + 1,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                if (i == 0) {
                  return ChoiceChip(
                    label: const Text('全部分组',
                        style: TextStyle(fontSize: 14)),
                    selected: _group.value.isEmpty,
                    onSelected: (_) {
                      _group.value = '';
                      _pruneSelected();
                    },
                  );
                }
                final g = groups[i - 1];
                return ChoiceChip(
                  label: Text(g, style: const TextStyle(fontSize: 14)),
                  selected: _group.value == g,
                  onSelected: (_) {
                    _group.value = g;
                    _pruneSelected();
                  },
                );
              },
            ),
          ),
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    '没有符合筛选的书源',
                    style:
                        TextStyle(fontSize: 14, color: BookTheme.text3),
                  ),
                )
              : ListView.builder(
                  itemCount: visible.length,
                  itemBuilder: (_, i) {
                    final s = visible[i];
                    final checked = selected.contains(s.key);
                    return ListTile(
                      selected: selecting && checked,
                      onLongPress:
                          selecting ? null : () => _enterSelecting(s),
                      onTap: selecting ? () => _toggleSelected(s) : null,
                      leading: selecting
                          ? Checkbox(
                              value: checked,
                              onChanged: (_) => _toggleSelected(s),
                            )
                          : null,
                      title: Text(
                        s.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 15),
                      ),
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
                        style: TextStyle(
                          fontSize: 13,
                          color: BookTheme.text3,
                        ),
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
                                BookSmallSwitch(
                                  value: s.enabled,
                                  onChanged: (v) =>
                                      _guard(_svc.setEnabled(s, v)),
                                ),
                                IconButton(
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 20,
                                  ),
                                  onPressed: () => _remove(s),
                                ),
                              ],
                            ),
                    );
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 14),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => goInstant(
                    () => BookSourceCheckPage(
                      packId: pack.id,
                      packName: pack.name,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    textStyle: const TextStyle(fontSize: 14),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: const Icon(Icons.fact_check_outlined, size: 20),
                  label: const Text('校验这个包'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _removePack(pack),
                  style: OutlinedButton.styleFrom(
                    textStyle: const TextStyle(fontSize: 14),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                  icon: const Icon(Icons.delete_outline, size: 20),
                  label: const Text('删除这个包'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
