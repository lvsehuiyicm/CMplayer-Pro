import 'dart:async' show unawaited;
import 'dart:io' show Directory, File;

import 'package:collection/collection.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs;
import 'package:ds_player/pages/book/book_cover_page.dart';
import 'package:ds_player/pages/book/book_info_page.dart';
import 'package:ds_player/pages/book/book_reading_record_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/pages/reader/novel_reader_page.dart';
import 'package:ds_player/pages/reader/original_reader_page.dart';
import 'package:ds_player/pages/book/book_search_page.dart';
import 'package:ds_player/pages/reader/pdf_reader_page.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/services/book/epub_import.dart';
import 'package:ds_player/services/book/mobi_import.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/infra/storage_permission.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/book/book_cover_service.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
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
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 书架 Tab：统一书柜——下载书/本地导入/在线收藏三类条目 +
/// 两种排列（列表/网格，筛选行末尾按钮切换）+ 一行筛选
/// （全部/在线/本地/搜索）+ 存储统计 +
/// 本地 TXT 导入（GBK 编码检测 + 智能断章）+ 导出 TXT。
class ShelfPage extends StatefulWidget {
  const ShelfPage({super.key});

  @override
  State<ShelfPage> createState() => _ShelfPageState();
}

class _ShelfPageState extends State<ShelfPage> {
  /// 书架排列只有两种（xu 2026-12-15）：false=列表（默认，
  /// 左封面右信息）/ true=网格（一排三本）；Pref 持久化。
  bool _shelfMode = Pref.shelfLayoutMode == 'shelf';

  // ===== 筛选状态（session 内记忆，不落盘）=====
  /// 来源一行筛选（xu 2026-12-15）：0 全部 / 1 在线
  /// （书源搜索出来的，含已下载）/ 2 本地（本地导入）
  int _sourceFilter = 0;

  /// 书架内搜书名（xu 2026-12-15 加回）：顶行搜索图标展开
  /// 输入行，按书名/作者过滤自己书架，不恢复旧顶栏。
  bool _shelfSearchOpen = false;
  String _shelfKeyword = '';
  final _shelfSearchController = TextEditingController();

  // ===== 本地书文件夹导入（xu 2026-12-14：自己选本地文件夹）=====
  /// 已选导入文件夹物理路径（Pref 持久化，'' = 未选；页内镜像驱动行显隐）
  String _bookFolder = Pref.bookImportFolder;

  /// 导入忙碌态（单文件/文件夹共用互斥，防两路并发导入交错）
  bool _importBusy = false;

  /// 长按多选删除（xu 2026-12-16）：小方框勾选、全选/反选、
  /// 本地/在线分别选；右上删除全部保留不动。
  bool _selecting = false;
  final _selected = <String>{};
  List<NovelShelfItem> _visibleBooks = const [];

  /// 文件夹扫描/导入进度文案（忙碌行展示，'' = 无进度只转圈）
  String _importStatus = '';

  static const _sourceLabels = ['全部', '在线', '本地'];

  /// 页级动作（initState 首绑 + build 条目就绪后合并条目 id 覆盖重绑）
  Map<String, VoidCallback> get _pageActions => {
    'shelf.layout': _toggleLayout,
    'shelf.clear': _clearAll,
    'shelf.import': _importLocal,
    'shelf.importFolder': _pickBookFolder,
    'shelf.rescanFolder': _rescanBookFolder,
    'shelf.search': _openBookSearch,
    'shelf.localSearch': _toggleShelfSearch,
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
    _shelfSearchController.dispose();
    UiActions.unbindOwner('shelf');
    super.dispose();
  }

  // ===== 入口动作 =====

  void _toggleLayout() {
    setState(() => _shelfMode = !_shelfMode);
    Pref.setShelfLayoutMode(_shelfMode ? 'shelf' : 'list');
  }

  void _openBookSearch() =>
      unawaited(goInstant(() => const BookSearchPage()));

  void _toggleShelfSearch() {
    setState(() {
      _shelfSearchOpen = !_shelfSearchOpen;
      if (!_shelfSearchOpen) {
        _shelfKeyword = '';
        _shelfSearchController.clear();
      }
    });
  }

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
        final sibling =
            parsed.coverBytes == null ? await _siblingCover(path) : null;
        await NovelDownloadService.to.importLocalBook(
          title: parsed.title,
          author: parsed.author,
          format: ext,
          chapters: parsed.chapters,
          htmlChapters: parsed.htmlChapters,
          toc: parsed.toc,
          assets: parsed.assets,
          coverBytes: parsed.coverBytes ?? sibling?.bytes,
          coverExt: parsed.coverBytes != null
              ? parsed.coverExt
              : sibling?.ext ?? 'jpg',
          localPath: localPath,
        );
        return true;
      default:
        return false;
    }
  }


  /// 源文件同名图片作封面（书旁边放的同名 jpg/png，阅读同款）：
  /// 校验图片魔数，拿不到返回 null。
  Future<({List<int> bytes, String ext})?> _siblingCover(String path) async {
    final base = p.withoutExtension(path);
    for (final ext in ['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp']) {
      final f = File('$base.$ext');
      if (!f.existsSync() || f.lengthSync() < 100) continue;
      final bytes = await f.readAsBytes();
      final real = ext == 'jpeg' ? 'jpg' : ext;
      final ok = switch (real) {
        'jpg' => bytes.length > 3 &&
            bytes[0] == 0xFF &&
            bytes[1] == 0xD8 &&
            bytes[2] == 0xFF,
        'png' => bytes.length > 4 && bytes[0] == 0x89 && bytes[1] == 0x50,
        'webp' => bytes.length > 12 &&
            String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF',
        'gif' => bytes.length > 4 &&
            String.fromCharCodes(bytes.sublist(0, 4)) == 'GIF8',
        _ => bytes.length > 2 && bytes[0] == 0x42 && bytes[1] == 0x4D,
      };
      if (ok) return (bytes: bytes, ext: real);
    }
    return null;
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
    final sibling = await _siblingCover(path);
    await NovelDownloadService.to.importLocalBook(
      title: p.basenameWithoutExtension(path),
      chapters: [
        for (final c in chapters) (title: c.title, content: c.content),
      ],
      coverBytes: sibling?.bytes,
      coverExt: sibling?.ext ?? 'jpg',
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
    return ValueListenableBuilder<int>(
      valueListenable: BookTheme.revision,
      builder: (context, _, _) => PopScope(
        canPop: !_selecting,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _selecting) _exitSelecting();
        },
        child: Scaffold(
        backgroundColor: BookTheme.scaffoldColor,
        body: SafeArea(
          child: Column(
            children: [
              _bookFolderBar(),
              if (_selecting) _selectionBar(),
              if (_shelfSearchOpen) _shelfSearchBar(),
              _filterBar(),
              _readingRecordBar(),
              Expanded(child: _grid(service)),
            ],
          ),
        ),
        ),
      ),
    );
  }

  /// 本地书文件夹行（xu 2026-12-15：只留文件夹图标，不显文件夹名）：
  /// 图标 +「文件夹导入」+「重新扫描」（已选才显）+ 搜索/导入/清空；导入中
  /// 显示转圈 + 进度文案，按钮收起防重复触发。
  Widget _bookFolderBar() {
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
                style: TextStyle(fontSize: 13.5, color: BookTheme.text2),
              ),
            ),
          ] else ...[
            TextButton(
              style: compact,
              onPressed: _pickBookFolder,
              child: const Text('文件夹导入', style: TextStyle(fontSize: 13.5)),
            ),
            if (_bookFolder.isNotEmpty)
              TextButton(
                style: compact,
                onPressed: _rescanBookFolder,
                child: const Text('重新扫描', style: TextStyle(fontSize: 13.5)),
              ),
            const Spacer(),
            IconButton(
              icon: Icon(
                Icons.search,
                size: 19,
                color: _shelfSearchOpen ? AppColors.primary : BookTheme.text2,
              ),
              tooltip: '搜书架里的书',
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              padding: EdgeInsets.zero,
              onPressed: _toggleShelfSearch,
            ),
            IconButton(
              icon: Icon(Icons.upload_file_outlined, size: 19, color: BookTheme.text2),
              tooltip: '导入本地书（txt/epub/mobi/azw3/pdf）',
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              padding: EdgeInsets.zero,
              onPressed: _importBusy ? null : _importLocal,
            ),
            Obx(
              () =>
                  // ignore: invalid_use_of_protected_member
                  NovelDownloadService.to.items.value.isNotEmpty
                  ? IconButton(
                      icon: Icon(Icons.delete_outline, size: 19, color: BookTheme.text2),
                      tooltip: '清空书架',
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      padding: EdgeInsets.zero,
                      onPressed: _clearAll,
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ],
      ),
    );
  }

  /// 书架内搜书名输入行（顶行搜索图标展开）：按书名/作者
  /// 过滤自己书架，关掉即清关键词恢复全量。
  Widget _shelfSearchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
      child: ClearableTextField(
        controller: _shelfSearchController,
        autofocus: true,
        decoration: const InputDecoration(
          hintText: '搜书架里的书名/作者',
          prefixIcon: Icon(Icons.search, size: 20),
          isDense: true,
        ),
        onChanged: (v) => setState(() => _shelfKeyword = v.trim()),
      ),
    );
  }

  /// 一行筛选（xu 2026-12-15）：全部 / 在线 / 本地 + 搜索，
  /// 四个按钮一样大小均匀一排；搜索进书源搜索页
  /// （底部搜索 tab 已取消，入口挪到这里）。
  Widget _filterBar() {
    final service = NovelDownloadService.to;
    return Obx(() {
      // ignore: invalid_use_of_protected_member
      final books = service.items.value.values.toList();
      final counts = [
        books.length,
        books.where((it) => it.kind != ShelfKind.local).length,
        books.where((it) => it.kind == ShelfKind.local).length,
      ];
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Row(
          children: [
            for (var i = 0; i < _sourceLabels.length; i++) ...[
              Expanded(child: _filterButton(i, counts[i])),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: _rowButton(
                label: '搜索',
                selected: false,
                onTap: () => unawaited(goInstant(() => const BookSearchPage())),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 44,
              height: 36,
              child: Material(
                color: BookTheme.surface,
                borderRadius: BorderRadius.circular(18),
                child: InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: _toggleLayout,
                  child: Icon(
                    _shelfMode
                        ? Icons.view_list_outlined
                        : Icons.grid_view_outlined,
                    size: 20,
                    color: BookTheme.text2,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }

  /// 阅读记录入口（xu 2026-12-15 照示意图）：筛选行下边一行
  /// 白色圆角卡，带最近读的那本，点进阅读记录页；没记录
  /// 也保留这一行，副标题写暂无阅读记录。
  Widget _readingRecordBar() {
    return Obx(() {
      final records = NovelDownloadService.to.items.values
          .where((e) => e.kind != ShelfKind.online)
          .toList()
        ..sort((a, b) {
          final t = b.lastReadAt.compareTo(a.lastReadAt);
          return t != 0 ? t : b.shelfTime.compareTo(a.shelfTime);
        });
      final latest = records.firstOrNull;
      final subtitle = latest == null
          ? '暂无阅读记录'
          : latest.chapterTotal == 0
          ? '最近读：${latest.vodName}'
          : '最近读：${latest.vodName} · 读到 '
                '${latest.lastReadChapter + 1}/${latest.chapterTotal} '
                '${latest.format == 'pdf' ? '页' : '章'}'
                '${latest.format == 'pdf' ? '' : ' · 本章${(latest.lastReadRatio * 100).clamp(0, 100).toStringAsFixed(0)}%'}';
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: BookTheme.surface,
            borderRadius: BorderRadius.circular(16),
            border: AppColors.cardBorder,
            boxShadow: AppColors.cardShadow,
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () =>
                  unawaited(goInstant(() => const BookReadingRecordPage())),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                child: Row(
                  children: [
                    Icon(
                      Icons.history,
                      size: 22,
                      color: AppColors.primary,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '阅读记录',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: BookTheme.text1,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: BookTheme.text3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right,
                      size: 22,
                      color: BookTheme.text3,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    });
  }

  Widget _filterButton(int i, int count) {
    return _rowButton(
      label: '${_sourceLabels[i]} $count',
      selected: _sourceFilter == i,
      onTap: () => setState(() => _sourceFilter = i),
    );
  }

  Widget _rowButton({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return SizedBox(
      height: 36,
      child: Material(
        color: selected ? AppColors.primary : BookTheme.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          child: Center(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                color: selected ? Colors.white : BookTheme.text2,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _grid(NovelDownloadService service) {
    return Obx(() {
      // ignore: invalid_use_of_protected_member
      final all = service.items.value.values.toList()
        ..sort((a, b) => b.shelfTime.compareTo(a.shelfTime));
      final kw = _shelfKeyword.toLowerCase();
      var books = all.where((it) {
        if (kw.isNotEmpty &&
            !it.vodName.toLowerCase().contains(kw) &&
            !it.author.toLowerCase().contains(kw)) {
          return false;
        }
        // 来源一行筛选：在线 = 非本地导入（书源书含已下载）
        switch (_sourceFilter) {
          case 1:
            if (it.kind == ShelfKind.local) return false;
          case 2:
            if (it.kind != ShelfKind.local) return false;
        }
        return true;
      }).toList();

      if (books.isEmpty && all.isEmpty) {
        return const EmptyState(
          '书架还是空的——在小说源详情页点「下载」，或点文件夹行导入图标/「文件夹导入」收书进来（txt/epub/mobi/azw3/pdf）',
          icon: Icons.menu_book_outlined,
        );
      }
      if (books.isEmpty) {
        return EmptyState(
          kw.isNotEmpty ? '书架里没找到「$_shelfKeyword」' : '该筛选下没有书',
          icon: Icons.filter_alt_off_outlined,
        );
      }

      // 条目级菜单 id（⋮ 与长按同函数）：覆盖式重绑幂等
      UiActions.bindScope('shelf', {
        ..._pageActions,
        for (var i = 0; i < books.length; i++)
          'shelf.menu.$i': () => _bookMenu(books[i]),
      });

      _visibleBooks = books;
      // 无封面联网补封面（后台排队，补到自动刷新，找不到留书脊）
      BookCoverService.ensureForShelfItems(books);
      return _shelfMode ? _bookGrid(books) : _bookList(books);
    });
  }

  void _enterSelecting(NovelShelfItem item) {
    setState(() {
      _selecting = true;
      _selected.add(item.key);
    });
  }

  void _exitSelecting() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggleSelected(NovelShelfItem item) {
    setState(() {
      if (!_selected.remove(item.key)) _selected.add(item.key);
    });
  }

  void _selectWhere(bool Function(NovelShelfItem) test) {
    setState(() {
      _selected
        ..clear()
        ..addAll(_visibleBooks.where(test).map((e) => e.key));
    });
  }

  Future<void> _deleteSelected() async {
    if (_selected.isEmpty) return;
    final n = _selected.length;
    final ok = await confirmAction(
      context,
      content: '删除选中的 $n 本书？已下载正文与本地导入书将一并删除',
      confirmText: '删除',
    );
    if (!ok || !mounted) return;
    final done = await NovelDownloadService.to.removeMany(_selected);
    _exitSelecting();
    SmartDialog.showToast('已删除 $done 本');
  }

  /// 多选操作行：× 退出 / 已选 N / 全选 / 反选 / 本地 / 在线 / 删除选中
  Widget _selectionBar() {
    Widget btn(String label, VoidCallback? onTap, {bool danger = false}) =>
        TextButton(
          onPressed: onTap,
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            minimumSize: const Size(0, 32),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13.5,
              color: danger ? AppColors.danger : null,
            ),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 2, 8, 2),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.close, size: 20),
            tooltip: '退出多选',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            padding: EdgeInsets.zero,
            onPressed: _exitSelecting,
          ),
          Text('已选 ${_selected.length} 本',
              style: const TextStyle(fontSize: 13.5)),
          const Spacer(),
          btn('全选', () => _selectWhere((_) => true)),
          btn('反选', () {
            setState(() {
              final visible = _visibleBooks.map((e) => e.key).toSet();
              final inverted = visible.difference(_selected);
              _selected
                ..removeWhere(visible.contains)
                ..addAll(inverted);
            });
          }),
          btn('本地', () => _selectWhere((e) => e.kind == ShelfKind.local)),
          btn('在线', () => _selectWhere((e) => e.kind != ShelfKind.local)),
          btn('删除选中', _selected.isEmpty ? null : _deleteSelected,
              danger: true),
        ],
      ),
    );
  }

  /// 列表排列（默认，照阅读截图1）：左封面，右书名（右上角
  /// 章节数徽标）/作者/读到哪章/状态行。
  Widget _bookList(List<NovelShelfItem> books) {
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: books.length,
      separatorBuilder: (_, _) => const Divider(height: 1, indent: 96),
      itemBuilder: (_, i) {
        final item = books[i];
        return InkWell(
          onTap: () => _selecting ? _toggleSelected(item) : _openBook(item),
          onLongPress: () => _enterSelecting(item),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_selecting)
                  Checkbox(
                    value: _selected.contains(item.key),
                    onChanged: (_) => _toggleSelected(item),
                  ),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: SizedBox(
                    width: 64,
                    height: 88,
                    child: BookCover(
                      coverUrl: item.vodPic,
                      title: item.vodName,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.vodName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: BookTheme.text1,
                              ),
                            ),
                          ),
                          if (item.chapterTotal > 0)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: BookTheme.hover,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '${item.chapterTotal}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: BookTheme.text3,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      _infoLine(
                        Icons.person_outline,
                        item.author.isEmpty ? '佚名' : item.author,
                      ),
                      _infoLine(Icons.schedule, _subtitleOf(item)),
                      _infoLine(Icons.explore_outlined, _remarksOf(item)),
                    ],
                  ),
                ),
                if (!_selecting)
                IconButton(
                  icon: Icon(
                    Icons.more_vert,
                    size: 20,
                    color: BookTheme.text3,
                  ),
                  onPressed: () => _bookMenu(item),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _infoLine(IconData icon, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        children: [
          Icon(icon, size: 14, color: BookTheme.text3),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: BookTheme.text3),
            ),
          ),
        ],
      ),
    );
  }

  /// 网格排列（照截图2的排法，不要木架样式）：一排三本，
  /// 封面/书脊卡 + 下方书名与进度，普通背景。
  Widget _bookGrid(List<NovelShelfItem> books) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 14,
        mainAxisSpacing: 16,
        childAspectRatio: 0.58,
      ),
      itemCount: books.length,
      itemBuilder: (_, i) => _gridBook(books[i]),
    );
  }

  Widget _gridBook(NovelShelfItem item) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _selecting ? _toggleSelected(item) : _openBook(item),
      onLongPress: () => _enterSelecting(item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: BookCover(coverUrl: item.vodPic, title: item.vodName),
                ),
                if (_selecting)
                  Positioned(
                    left: 0,
                    top: 0,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: BookTheme.surface.withValues(alpha: 0.85),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Checkbox(
                        value: _selected.contains(item.key),
                        onChanged: (_) => _toggleSelected(item),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Text(
            item.vodName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, color: BookTheme.text1),
          ),
          Text(
            _subtitleOf(item),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: BookTheme.text3),
          ),
        ],
      ),
    );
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
      final type = LegadoBookService.shelfSourceType(item);
      final label = switch (type) {
        1 => '音频 · ',
        2 => '漫画 · ',
        3 => '文件 · ',
        4 => '视频 · ',
        _ => '',
      };
      return '$label${item.site['sourceName'] ?? '书源'} · ${item.chapterTotal} 章';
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
    final pct =
        ((item.lastReadChapter + item.lastReadRatio) / item.chapterTotal * 100)
        .clamp(0, 100)
        .toStringAsFixed(0);
    return '读到 ${item.lastReadChapter + 1}/${item.chapterTotal} 章 · $pct%';
  }

  /// 点击分发：在线条目跳详情阅读；离线/本地书直接进离线阅读。
  /// [autoReader]：直接点击=true（解析完成后自动跳全屏阅读）；长按菜单
  /// 「去下载（选章）」=false（去详情是为了选章下载，不是阅读）
  void _openBook(NovelShelfItem item, {bool autoReader = true}) {
    // 书源音频/视频/文件条目：回详情页听/看/下载，
    // 小说/漫画走阅读器（离线章漫画判定在阅读控制器）
    if (item.kind == ShelfKind.legado) {
      final type = LegadoBookService.shelfSourceType(item);
      if (type == 1 || type == 3 || type == 4) {
        unawaited(_openLegadoInfo(item));
        return;
      }
    }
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

  /// 书源非小说条目打开：按 site 里的 sourceUrl/bookUrl
  /// 重建书籍跳详情页；原书源已删则提示，不进死页。
  Future<void> _openLegadoInfo(NovelShelfItem item) async {
    await LegadoSourceService.to.ensureLoaded();
    if (!mounted) return;
    final sourceUrl = item.site['sourceUrl']?.toString() ?? '';
    final source = LegadoSourceService.to.byUrl(sourceUrl);
    if (source == null) {
      SmartDialog.showToast('原书源已被删除，请重新导入书源或换源');
      return;
    }
    final book = LegadoBook(
      source: source,
      name: item.vodName,
      author: item.author,
      coverUrl: item.vodPic,
      bookUrl: item.site['bookUrl']?.toString() ?? item.vodId,
      tocUrl: item.site['tocUrl']?.toString() ?? '',
      downloadUrls: (item.site['downloadUrls'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const [],
      canReName: item.site['canReName'] == true,
    );
    goInstant(() => BookInfoPage(book: book));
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
      ('cover', Icons.image_outlined, '换封面'),
      (
        'remove',
        Icons.delete_outline,
        item.kind == ShelfKind.online ? '从书架移除' : '删除',
      ),
    ];
    final action = await showAppSheetBox<String>(
      context,
      backgroundColor: BookTheme.surface,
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
                        : BookTheme.text1,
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
        goInstant(() => SwitchSourcePage(item: item));
      case 'cover':
        goInstant(() => BookCoverPage(
              name: item.vodName,
              author: item.author,
              onPick: (c) async =>
                  (await BookCoverService.applyToShelf(item, c)).isNotEmpty,
            ));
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
      goInstant(() => PdfReaderPage(item: item));
      return;
    }
    // epub/mobi/azw3 原版排版阅读（旧导入无原版数据且源文件
    // 不在时回落纯文本阅读器）
    if ((item.format == 'epub' ||
            item.format == 'mobi' ||
            item.format == 'azw3') &&
        (NovelDownloadService.hasOriginal(item.key) ||
            item.localPath.isNotEmpty)) {
      goInstant(() => OriginalReaderPage(item: item));
      return;
    }
    if (!Get.isRegistered<ReaderController>()) {
      Get.put(ReaderController());
    }
    Get.find<ReaderController>().enterOffline(item);
    goInstant<void>(() => const NovelReaderPage(), name: Routes.reader);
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
