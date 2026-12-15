import 'dart:async' show unawaited;
import 'dart:io' show Directory, File;

import 'package:collection/collection.dart';
import 'package:ds_player/common/density.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/widgets/vod_card.dart'
    show VodCardLayout, vodCardLayoutFromPref;
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs;
import 'package:ds_player/pages/book/book_info_page.dart';
import 'package:ds_player/pages/book/book_mine_page.dart';
import 'package:ds_player/pages/reader/pdf_reader_page.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/services/book/epub_import.dart';
import 'package:ds_player/services/book/mobi_import.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/media/txt_export.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/chapter_parser.dart';
import 'package:ds_player/utils/extension/num_ext.dart' show formatBytes;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/txt_codec.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 书架 Tab（docs/reader/BOOKSHELF-DESIGN.md）：统一书柜——下载书/本地导入/在线收藏
/// 三类条目 + 7 种卡片布局 + 搜索 + 双维筛选（形态×来源）+ 存储统计 +
/// 本地 TXT 导入（GBK 编码检测 + 智能断章）+ 导出 TXT。
class ShelfPage extends StatefulWidget {
  const ShelfPage({super.key});

  @override
  State<ShelfPage> createState() => _ShelfPageState();
}

class _ShelfPageState extends State<ShelfPage> {
  /// 布局以 State 字段驱动（favorite_page 同款：Pref 仅持久化）
  /// 页内布局 Rx：Obx 消费依赖读取，切布局自动重建（不再 forceAppUpdate）
  final Rx<VodCardLayout> _layout = vodCardLayoutFromPref(Pref.shelfCardLayout)
      .obs;

  // ===== 筛选状态（session 内记忆，不落盘）=====
  /// 内容形态：0 全部 / 1 小说 / 2 漫画
  int _kindFilter = 0;

  /// 来源：0 全部 / 1 离线（下载+本地）/ 2 在线 / 3 本地导入
  int _sourceFilter = 0;
  bool _searching = false;
  final _searchCtrl = TextEditingController();

  // ===== 本地书文件夹导入（xu 2026-12-14：自己选本地文件夹）=====
  /// 已选导入文件夹物理路径（Pref 持久化，'' = 未选；页内镜像驱动行显隐）
  String _bookFolder = Pref.bookImportFolder;

  /// 导入忙碌态（单文件/文件夹共用互斥，防两路并发导入交错）
  bool _importBusy = false;

  /// 文件夹扫描/导入进度文案（忙碌行展示，'' = 无进度只转圈）
  String _importStatus = '';

  static const _kindLabels = ['全部', '小说', '漫画'];
  static const _sourceLabels = ['全部', '离线', '在线', '本地导入'];

  /// 页级动作（initState 首绑 + build 条目就绪后合并条目 id 覆盖重绑）
  Map<String, VoidCallback> get _pageActions => {
    'shelf.layout': _pickLayout,
    'shelf.clear': _clearAll,
    'shelf.import': _importLocal,
    'shelf.importFolder': _pickBookFolder,
    'shelf.rescanFolder': _rescanBookFolder,
    'shelf.search': _toggleSearch,
    'shelf.stat': _showStorageStat,
    'shelf.open.online': _openFirstOnline,
  };

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('shelf', _pageActions);
  }

  @override
  void dispose() {
    UiActions.unbindOwner('shelf');
    _searchCtrl.dispose();
    super.dispose();
  }

  // ===== 入口动作 =====

  Future<void> _pickLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: _layout.value,
    );
    if (picked == null || picked == _layout.value) return;
    _layout.value = picked;
    Pref.setShelfCardLayout(picked.name);
  }

  void _toggleSearch() => setState(() {
    _searching = !_searching;
    if (!_searching) _searchCtrl.clear();
  });

  Future<void> _clearAll() async {
    final service = NovelDownloadService.to;
    if (service.items.isEmpty) return;
    if (await confirmAction(
      context,
      content: '确定清空全部书架？已下载正文与本地导入书将一并删除',
      confirmText: '清空',
    )) {
      await service.clearAll();
      SmartDialog.showToast('书架已清空');
    }
  }

  /// 本地书支持格式（单文件/文件夹导入共用）
  static const _bookExtensions = ['txt', 'epub', 'mobi', 'azw3', 'pdf'];

  /// 单本导入分发：按扩展名走 txt/epub/mobi/azw3/pdf 各自解析，
  /// 统一落书架管线。空文件/无正文返回 false（调用方计数跳过）；
  /// 解析失败抛中文异常。[localPath] 文件夹导入传源文件物理路径
  /// 作去重身份；单文件导入经 file_picker 拿的是 cache 拷贝路径，
  /// 不传（不记、不去重）。
  Future<bool> _importBookPath(String path, {String localPath = ''}) async {
    final ext = p.extension(path).toLowerCase().replaceFirst('.', '');
    final fallbackTitle = p.basenameWithoutExtension(path);
    switch (ext) {
      case 'txt':
        return _importTxtPath(path, localPath: localPath);
      case 'pdf':
        await NovelDownloadService.to.importPdfBook(
          title: fallbackTitle,
          sourcePath: path,
          localPath: localPath,
        );
        return true;
      case 'epub':
      case 'mobi':
      case 'azw3':
        final bytes = await File(path).readAsBytes();
        if (bytes.isEmpty) return false;
        final parsed = ext == 'epub'
            ? EpubImport.parse(bytes, fallbackTitle: fallbackTitle)
            : MobiImport.parse(
                bytes,
                fallbackTitle: fallbackTitle,
                isAzw3: ext == 'azw3',
              );
        await NovelDownloadService.to.importLocalBook(
          title: parsed.title,
          author: parsed.author,
          format: ext,
          chapters: parsed.chapters,
          coverBytes: parsed.coverBytes,
          coverExt: parsed.coverExt,
          localPath: localPath,
        );
        return true;
      default:
        return false;
    }
  }

  /// 单本 TXT 导入：读文件 → 编码检测（GBK 等）→ 智能断章
  /// → 按章切文件落盘（复用离线管线）。
  Future<bool> _importTxtPath(String path, {String localPath = ''}) async {
    final bytes = await File(path).readAsBytes();
    if (bytes.isEmpty) return false;
    final text = decodeTxtBytes(bytes);
    if (text.trim().isEmpty) return false;
    final chapters = ChapterParser.parse(text);
    if (chapters.isEmpty ||
        chapters.every((c) => c.content.trim().isEmpty)) {
      return false;
    }
    await NovelDownloadService.to.importLocalBook(
      title: p.basenameWithoutExtension(path),
      chapters: [
        for (final c in chapters) (title: c.title, content: c.content),
      ],
      localPath: localPath,
    );
    return true;
  }

  /// 本地书导入：多选文件逐本导入（txt/epub/mobi/azw3/pdf）。
  /// file_picker 12：取消返回空列表；默认不带 data 只给路径（大文件防 OOM）
  Future<void> _importLocal() async {
    if (_importBusy) return;
    setState(() => _importBusy = true);
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: _bookExtensions,
      );
      if (picked.isEmpty) return;
      final okByFormat = <String, int>{};
      for (final f in picked) {
        final path = f.path;
        if (path == null) continue;
        try {
          if (await _importBookPath(path)) {
            final ext =
                p.extension(path).toLowerCase().replaceFirst('.', '');
            okByFormat[ext] = (okByFormat[ext] ?? 0) + 1;
          } else {
            SmartDialog.showToast('《${p.basename(path)}》是空文件，已跳过');
          }
        } catch (e) {
          SmartDialog.showToast('《${p.basename(path)}》导入失败：$e');
        }
      }
      if (okByFormat.isNotEmpty) {
        final total = okByFormat.values.fold(0, (a, b) => a + b);
        SmartDialog.showToast('已导入 $total 本到书架（${_formatCounts(okByFormat)}）');
      }
    } finally {
      if (mounted) setState(() => _importBusy = false);
    }
  }

  /// 按格式计数文案（如 txt 2 本 · epub 1 本）
  String _formatCounts(Map<String, int> counts) => [
        for (final ext in _bookExtensions)
          if ((counts[ext] ?? 0) > 0) '$ext ${counts[ext]} 本',
      ].join(' · ');

  // ===== 文件夹导入（xu 2026-12-14：书籍导入自己选本地文件夹）=====

  /// 存储权限前置（照 py 文件夹导入 FolderImport 同款）：没「所有文件
  /// 访问」时 dart:io 列不出目录，先走授权流程再进选择器/扫描，
  /// 免得用户选完文件夹扫出 0 本。false = 已 toast，调用方终止。
  Future<bool> _ensureStorageForFolder() async {
    if (await StoragePermission.has()) return true;
    final err = await StoragePermission.ensureCompatible();
    if (err != null) {
      SmartDialog.showToast(err);
      return false;
    }
    return true;
  }

  /// 选择文件夹导入：系统目录选择器（PathPicker，Android 走 SAF
  /// 持久化授权 + 物理路径解析，与源文件夹导入同一通道）→ 递归扫
  /// .txt 逐本导入。取消静默返回。
  Future<void> _pickBookFolder() async {
    if (_importBusy) return;
    setState(() => _importBusy = true);
    try {
      if (!await _ensureStorageForFolder()) return;
      final dirPath = await PathPicker.pickDirectory();
      if (dirPath == null || dirPath.isEmpty) return;
      await _scanBookFolder(dirPath);
    } finally {
      if (mounted) {
        setState(() {
          _importBusy = false;
          _importStatus = '';
        });
      }
    }
  }

  /// 重新扫描已选文件夹：补导入后来放进去的新书（已导入的按源路径
  /// 去重跳过）。还没选过文件夹时等同「选择文件夹导入」。
  Future<void> _rescanBookFolder() async {
    if (_importBusy) return;
    if (_bookFolder.isEmpty) {
      await _pickBookFolder();
      return;
    }
    setState(() => _importBusy = true);
    try {
      if (!await _ensureStorageForFolder()) return;
      await _scanBookFolder(_bookFolder);
    } finally {
      if (mounted) {
        setState(() {
          _importBusy = false;
          _importStatus = '';
        });
      }
    }
  }

  /// 递归枚举文件夹下全部本地书（txt/epub/mobi/azw3/pdf；异步逐目录走，不跟符号链接防环；
  /// 隐藏目录/隐藏文件跳过——多为回收站/缓存，扫进来只会出假书；
  /// 子目录读不了跳过该子目录不整体失败）。返回文件列表与顶层
  /// 是否可读（顶层列不出 = 没权限，不能当空文件夹报 0 本）。
  Future<({List<File> files, bool topReadable})> _collectBookFiles(
    Directory root,
  ) async {
    final files = <File>[];
    var topReadable = true;
    final queue = <Directory>[root];
    for (var head = 0; head < queue.length; head++) {
      final dir = queue[head];
      try {
        await for (final entity in dir.list(followLinks: false)) {
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          if (entity is Directory) {
            queue.add(entity);
          } else if (entity is File &&
              _bookExtensions.contains(
                  p.extension(name).toLowerCase().replaceFirst('.', ''))) {
            files.add(entity);
          }
        }
      } catch (_) {
        if (dir.path == root.path) topReadable = false;
      }
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
    return (files: files, topReadable: topReadable);
  }

  /// 扫描 + 导入一个文件夹（调用方已置 _importBusy）：文件夹可读即
  /// 持久化（Pref + 页内镜像），之后「重新扫描」免再选；逐本按源
  /// 文件路径去重（存量条目 localPath 集合），空/读不了的跳过计数，
  /// 末尾一并报数：新增 N 本 / 已存在 M 本（/ 跳过 K 本）。
  Future<void> _scanBookFolder(String dirPath) async {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) {
      SmartDialog.showToast('文件夹不存在或无法访问');
      return;
    }
    if (mounted) setState(() => _importStatus = '正在扫描文件夹…');
    final collected = await _collectBookFiles(dir);
    if (!collected.topReadable) {
      SmartDialog.showToast('文件夹无法读取：请先给 CMplayer 开「所有文件访问」权限');
      return;
    }
    // 可读即记住这个文件夹（哪怕这次没扫到书，以后放新书可重新扫描）
    Pref.setBookImportFolder(dirPath);
    if (mounted) setState(() => _bookFolder = dirPath);
    final files = collected.files;
    if (files.isEmpty) {
      SmartDialog.showToast('文件夹里没有 txt/epub/mobi/azw3/pdf 书');
      return;
    }
    final existing = <String>{
      for (final item in NovelDownloadService.to.items.values)
        if (item.localPath.isNotEmpty) p.normalize(item.localPath),
    };
    var added = 0, existed = 0, skipped = 0;
    final addedByFormat = <String, int>{};
    for (var i = 0; i < files.length; i++) {
      final filePath = p.normalize(files[i].path);
      if (existing.contains(filePath)) {
        existed++;
        continue;
      }
      if (mounted && (i % 5 == 0 || i == files.length - 1)) {
        setState(
          () => _importStatus =
              '正在导入 ${i + 1}/${files.length}：《${p.basenameWithoutExtension(filePath)}》',
        );
      }
      // 每本之间让一帧给 UI（进度行/转圈能动）；单本解码+断章仍在
      // 主 isolate（与单文件导入同路），超大单本会短暂卡一下
      await Future<void>.delayed(Duration.zero);
      try {
        if (await _importBookPath(filePath, localPath: filePath)) {
          added++;
          final ext =
              p.extension(filePath).toLowerCase().replaceFirst('.', '');
          addedByFormat[ext] = (addedByFormat[ext] ?? 0) + 1;
          existing.add(filePath);
        } else {
          skipped++; // 空文件/纯空白
        }
      } catch (_) {
        skipped++; // 读不了/解码失败：跳过不中断整批，末尾计数报数
      }
    }
    SmartDialog.showToast(
      '新增 $added 本'
      '${added > 0 ? '（${_formatCounts(addedByFormat)}）' : ''}'
      '，已存在 $existed 本'
      '${skipped > 0 ? '，跳过 $skipped 本（空文件或读不了）' : ''}',
    );
  }

  /// 存储统计弹层（正文目录 + 图片缓存 + 清理入口）
  Future<void> _showStorageStat() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('存储占用'),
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
                    label: const Text('清理图片缓存'),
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
          TextButton(onPressed: Get.back, child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _statRow(String label, int bytes) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      children: [
        Text(label, style: const TextStyle(fontSize: 13)),
        const Spacer(),
        Text(
          formatBytes(bytes),
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ],
    ),
  );

  // ===== 列表构建 =====

  @override
  Widget build(BuildContext context) {
    final service = NovelDownloadService.to;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 48,
        titleSpacing: 16,
        title: _searching
            ? ClearableTextField(
                controller: _searchCtrl,
                autofocus: true,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  hintText: '搜索书名/作者',
                  isDense: true,
                  border: InputBorder.none,
                ),
              )
            : const Text('书架'),
        actions: [
          IconButton(
            icon: Icon(_searching ? Icons.search_off : Icons.search, size: 20),
            tooltip: '搜索',
            onPressed: _toggleSearch,
          ),
          IconButton(
            icon: const Icon(Icons.grid_view_outlined, size: 20),
            tooltip: '布局',
            onPressed: _pickLayout,
          ),
          IconButton(
            icon: const Icon(Icons.upload_file_outlined, size: 20),
            tooltip: '导入本地书（txt/epub/mobi/azw3/pdf）',
            onPressed: _importBusy ? null : _importLocal,
          ),
          IconButton(
            icon: const Icon(Icons.storage_outlined, size: 20),
            tooltip: '存储统计',
            onPressed: _showStorageStat,
          ),
          IconButton(
            icon: const Icon(Icons.download_outlined),
            tooltip: '下载管理',
            onPressed: () => Get.toNamed(Routes.downloads),
          ),
          Obx(
            () =>
                // ignore: invalid_use_of_protected_member
                service.items.value.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.delete_outline, size: 20),
                    tooltip: '清空书架',
                    onPressed: _clearAll,
                  )
                : const SizedBox.shrink(),
          ),
          // 书籍「我的」入口（xu 2026-12-15 底栏改书架/发现/
          // 搜索/主页，书源管理+阅读记录挪到这里推入）
          IconButton(
            icon: const Icon(Icons.person_outline, size: 20),
            tooltip: '我的（书源管理）',
            onPressed: () =>
                unawaited(pushInstant(context, const BookMinePage())),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            _bookFolderBar(),
            _filterBar(),
            Expanded(child: _grid(service)),
          ],
        ),
      ),
    );
  }

  /// 本地书文件夹行：未选 = 「选择文件夹导入」入口；已选 = 文件夹名
  /// +「重新扫描」（补新书）+「选择文件夹导入」（换文件夹）；导入中
  /// 显示转圈 + 进度文案，按钮收起防重复触发。
  Widget _bookFolderBar() {
    final folderName = _bookFolder.isEmpty
        ? ''
        : (p.basename(_bookFolder).isEmpty
              ? _bookFolder
              : p.basename(_bookFolder));
    final compact = TextButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      minimumSize: const Size(0, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 0),
      child: Row(
        children: [
          Icon(
            Icons.folder_outlined,
            size: 18,
            color: AppColors.primary,
          ),
          const SizedBox(width: 6),
          if (_importBusy) ...[
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _importStatus.isEmpty ? '正在导入…' : _importStatus,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, color: AppColors.text2),
              ),
            ),
          ] else ...[
            Expanded(
              child: Text(
                _bookFolder.isEmpty ? '本地书文件夹：未选择' : '本地书文件夹：$folderName',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, color: AppColors.text2),
              ),
            ),
            if (_bookFolder.isNotEmpty)
              TextButton(
                style: compact,
                onPressed: _rescanBookFolder,
                child: const Text('重新扫描', style: TextStyle(fontSize: 12.5)),
              ),
            TextButton(
              style: compact,
              onPressed: _pickBookFolder,
              child: const Text('选择文件夹导入', style: TextStyle(fontSize: 12.5)),
            ),
          ],
        ],
      ),
    );
  }

  /// 双维筛选 chips（形态 × 来源，正交 AND，带计数）
  Widget _filterBar() {
    final service = NovelDownloadService.to;
    return Obx(() {
      // ignore: invalid_use_of_protected_member
      final books = service.items.value.values.toList();
      int count(bool Function(NovelShelfItem) test) => books.where(test).length;
      bool isNovel(NovelShelfItem it) =>
          it.sourceKind != 'comic'; // 现仅书源分形态，下载/本地均 novel
      return Column(
        children: [
          _chipRow(
            _kindLabels,
            _kindFilter,
            (i) => setState(() => _kindFilter = i),
            counts: [
              books.length,
              count(isNovel),
              count((it) => it.sourceKind == 'comic'),
            ],
          ),
          _chipRow(
            _sourceLabels,
            _sourceFilter,
            (i) => setState(() => _sourceFilter = i),
            counts: [
              books.length,
              count((it) => it.kind != ShelfKind.online),
              count((it) => it.kind == ShelfKind.online),
              count((it) => it.kind == ShelfKind.local),
            ],
          ),
        ],
      );
    });
  }

  Widget _chipRow(
    List<String> labels,
    int selected,
    ValueChanged<int> onTap, {
    required List<int> counts,
  }) {
    return SizedBox(
      height: 34,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: labels.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final sel = i == selected;
          return ChoiceChip(
            label: Text('${labels[i]} ${counts[i]}'),
            selected: sel,
            labelStyle: TextStyle(
              fontSize: 12,
              color: sel ? Colors.white : AppColors.text2,
            ),
            selectedColor: AppColors.primary,
            showCheckmark: false,
            onSelected: (_) => onTap(i),
          );
        },
      ),
    );
  }

  Widget _grid(NovelDownloadService service) {
    return Obx(() {
      // ignore: invalid_use_of_protected_member
      final all = service.items.value.values.toList()
        ..sort((a, b) => b.shelfTime.compareTo(a.shelfTime));
      final query = _searchCtrl.text.trim().toLowerCase();
      var books = all.where((it) {
        // 形态维
        if (_kindFilter == 1 && it.sourceKind == 'comic') return false;
        if (_kindFilter == 2 && it.sourceKind != 'comic') return false;
        // 来源维
        switch (_sourceFilter) {
          case 1:
            if (it.kind == ShelfKind.online) return false;
          case 2:
            if (it.kind != ShelfKind.online) return false;
          case 3:
            if (it.kind != ShelfKind.local) return false;
        }
        // 搜索
        if (query.isNotEmpty &&
            !it.vodName.toLowerCase().contains(query) &&
            !it.author.toLowerCase().contains(query)) {
          return false;
        }
        return true;
      }).toList();

      if (books.isEmpty && all.isEmpty) {
        return const EmptyState(
          '书架还是空的——在小说源详情页点「下载」，或点上方「导入本地书」/「选择文件夹导入」收书进来（txt/epub/mobi/azw3/pdf）',
          icon: Icons.menu_book_outlined,
        );
      }
      if (books.isEmpty) {
        return const EmptyState('该筛选下没有书', icon: Icons.filter_alt_off_outlined);
      }

      final layout = _layout.value;
      final width = MediaQuery.sizeOf(context).width;
      final isGrid =
          layout == VodCardLayout.grid ||
          layout == VodCardLayout.posterLarge ||
          layout == VodCardLayout.still;

      // 条目级菜单 id（⋮ 与长按同函数）：覆盖式重绑幂等；id 指向全量列表
      UiActions.bindScope('shelf', {
        ..._pageActions,
        for (var i = 0; i < books.length; i++)
          'shelf.menu.$i': () => _bookMenu(books[i]),
      });

      Widget bookCard(NovelShelfItem item) {
        final vod = T4Vod(
          vodId: item.vodId,
          vodName: item.vodName,
          vodPic: item.vodPic,
          vodRemarks: _remarksOf(item),
        );
        // 长按菜单走卡片内建通道（OK 长按/触摸长按同源，2026-10-07 焦点
        // 审计：外层裸 GD 的长按遥控不可达）
        final entry = isGrid
            ? vodGridCardOf(
                layout,
                vod,
                onTap: (_) => _openBook(item),
                subtitle: _subtitleOf(item),
                onLongPress: () => _bookMenu(item),
              )
            : vodListCardOf(
                layout,
                vod,
                onTap: (_) => _openBook(item),
                subtitle: _subtitleOf(item),
                onLongPress: () => _bookMenu(item),
              );
        // 列表族行尾 ⋮：菜单入口显性化（原型 09；长按入口保留，只增不减）。
        // entry 必须是非 positioned 子项（SliverList item 高度无界，
        // Stack 全 positioned 子项会炸 size.isFinite 断言）
        if (isGrid) return entry;
        return Stack(
          children: [
            entry,
            Positioned(
              right: 4,
              top: 0,
              bottom: 0,
              child: Center(
                child: SizedBox(
                  width: Ds.iconButtonSize,
                  height: Ds.iconButtonSize,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.more_vert,
                      size: Ds.ic3,
                      color: AppColors.text3,
                    ),
                    onPressed: () => _bookMenu(item),
                  ),
                ),
              ),
            ),
          ],
        );
      }

      return isGrid
          ? GridView.builder(
              padding: const EdgeInsets.all(8),
              gridDelegate: vodLayoutDelegate(
                layout,
                width,
                padding: const EdgeInsets.all(8),
              ),
              itemCount: books.length,
              itemBuilder: (context, i) => bookCard(books[i]),
            )
          : ListView.separated(
              padding: const EdgeInsets.all(8),
              itemCount: books.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, i) => bookCard(books[i]),
            );
    });
  }

  // ===== 条目文案与交互 =====

  /// 封面右上角标（remarks 位）
  String _remarksOf(NovelShelfItem item) {
    if (item.kind == ShelfKind.online && item.doneCount == 0) {
      return '在线';
    }
    if (item.status == 'downloading' && item.pendingCount > 0) {
      return '下载中 ${item.doneCount}/${item.chapterTotal}';
    }
    if (item.failedCount > 0) return '失败 ${item.failedCount} 章';
    if (item.format == 'pdf') {
      return item.chapterTotal > 0 ? 'PDF · ${item.chapterTotal} 页' : 'PDF';
    }
    if (item.kind == ShelfKind.local) {
      final fmt = item.format.isEmpty ? '本地' : item.format.toUpperCase();
      return '$fmt · ${item.chapterTotal} 章';
    }
    if (item.kind == ShelfKind.legado) {
      return '${item.site['sourceName'] ?? '书源'} · ${item.chapterTotal} 章';
    }
    return '已下 ${item.doneCount}/${item.chapterTotal}';
  }

  /// 副标题：续读位置 + 百分比
  String _subtitleOf(NovelShelfItem item) {
    if (item.format == 'pdf') {
      if (item.chapterTotal == 0) return 'PDF · 点击阅读';
      final pct = ((item.lastReadChapter + 1) / item.chapterTotal * 100)
          .clamp(0, 100)
          .toStringAsFixed(0);
      return '读到 ${item.lastReadChapter + 1}/${item.chapterTotal} 页 · $pct%';
    }
    if (item.chapterTotal == 0) {
      return item.author.isEmpty ? '在线书 · 点击阅读' : item.author;
    }
    final pct = (item.lastReadChapter / item.chapterTotal * 100)
        .clamp(0, 100)
        .toStringAsFixed(0);
    return '读到 ${item.lastReadChapter + 1}/${item.chapterTotal} 章 · $pct%';
  }

  /// 点击分发：在线条目跳详情阅读；离线/本地书直接进离线阅读。
  /// [autoReader]：直接点击=true（解析完成后自动跳全屏阅读）；长按菜单
  /// 「去下载（选章）」=false（去详情是为了选章下载，不是阅读）
  void _openBook(NovelShelfItem item, {bool autoReader = true}) {
    if (item.kind == ShelfKind.online && item.doneCount == 0) {
      final siteKey = item.site['key']?.toString() ?? '';
      if (siteKey.isEmpty) {
        SmartDialog.showToast('原源信息缺失，请重新收藏');
        return;
      }
      Get.toNamed(
        Routes.detail,
        arguments: DetailArgs(
          siteKey: siteKey,
          vod: T4Vod(
            vodId: item.vodId,
            vodName: item.vodName,
            vodPic: item.vodPic,
            vodRemarks: '',
          ),
          autoReader: autoReader,
        ),
      );
      return;
    }
    _openOffline(item);
  }

  /// 长按菜单（按条目类型分组动作）
  Future<void> _bookMenu(NovelShelfItem item) async {
    final entries = <(String, IconData, String)>[
      // value / icon / label
      if (item.doneCount > 0) ('export', Icons.ios_share, '导出 TXT'),
      if (item.kind == ShelfKind.online)
        ('download', Icons.download, '去下载（选章）'),
      if (item.kind == ShelfKind.shelf) ('update', Icons.update, '检查章节更新'),
      if (item.kind == ShelfKind.legado)
        ('switchSource', Icons.swap_horiz, '换源'),
      (
        'remove',
        Icons.delete_outline,
        item.kind == ShelfKind.online ? '从书架移除' : '删除',
      ),
    ];
    final action = await showAppSheetBox<String>(
      context,
      backgroundColor: AppColors.bgSurface,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (value, icon, label) in entries)
              ListTile(
                leading: Icon(
                  icon,
                  size: 18,
                  color: value == 'remove' ? AppColors.danger : null,
                ),
                title: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    color: value == 'remove'
                        ? AppColors.danger
                        : AppColors.text1,
                  ),
                ),
                onTap: () => Get.back(result: value),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    final service = NovelDownloadService.to;
    switch (action) {
      case 'export':
        await TxtExporter.export(item);
      case 'download':
        _openBook(item, autoReader: false); // 在线条目 → 详情页发起选章下载
      case 'switchSource':
        Get.to(() => SwitchSourcePage(item: item));
      case 'update':
        final n = await service.checkUpdates(item.key);
        SmartDialog.showToast(switch (n) {
          -1 => '检查失败（源不可达）',
          0 => '暂无更新',
          _ => '新增 $n 章已入队下载',
        });
      case 'remove':
        final ok = await confirmAction(
          context,
          content: '删除《${item.vodName}》？已下载正文将一并删除',
          confirmText: '删除',
        );
        if (ok) {
          await service.remove(item.key);
          SmartDialog.showToast('已删除');
        }
    }
  }

  /// 离线阅读：PDF 走逐页渲染页；其余无 T4 请求，章节表来自
  /// novelShelf meta + 已下文件
  void _openOffline(NovelShelfItem item) {
    if (item.format == 'pdf') {
      Get.to(() => PdfReaderPage(item: item));
      return;
    }
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(item);
    Get.toNamed(Routes.reader);
  }

  /// 自化验收入口：打开第一个可在线阅读的书（书架→详情→自动全屏链路）
  void _openFirstOnline() {
    // ignore: invalid_use_of_protected_member
    final books = NovelDownloadService.to.items.value.values;
    final item = books
        .where(
          (e) => e.kind == ShelfKind.online && e.doneCount == 0,
        )
        .firstOrNull;
    if (item == null) {
      SmartDialog.showToast('书架无可在线阅读的书');
      return;
    }
    _openBook(item);
  }
}
