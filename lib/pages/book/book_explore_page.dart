import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';

import 'package:ds_player/pages/book/book_source_manage_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍发现：选书源 → 分类/排行 → 书单，分页加载更多。
class BookExplorePage extends StatefulWidget {
  const BookExplorePage({super.key});

  @override
  State<BookExplorePage> createState() => _BookExplorePageState();
}

class _BookExplorePageState extends State<BookExplorePage> {
  final _source = Rxn<LegadoSource>();
  final _items = RxList<LegadoExploreItem>();
  final _selected = Rxn<LegadoExploreItem>();
  final _books = RxList<LegadoBook>();
  final _loading = false.obs;
  final _error = ''.obs;
  int _page = 1;
  bool _hasMore = false;

  List<LegadoSource> get _explorable => LegadoSourceService.to.enabled
      .where((s) => s.explorable && s.type == 0)
      .toList();

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  Future<void> _init() async {
    await LegadoSourceService.to.ensureLoaded();
    final list = _explorable;
    if (list.isNotEmpty && _source.value == null) {
      await _pickSource(list.first);
    }
  }

  Future<void> _pickSource(LegadoSource source) async {
    _source.value = source;
    _items.clear();
    _books.clear();
    _selected.value = null;
    _error.value = '';
    _loading.value = true;
    try {
      final items = await LegadoBookService.exploreItems(source);
      _items.assignAll(items);
      final first = items.where((e) => e.url.isNotEmpty).firstOrNull;
      if (first != null) await _pickItem(first);
    } catch (e) {
      _error.value = '$e';
    } finally {
      _loading.value = false;
    }
  }

  Future<void> _pickItem(LegadoExploreItem item) async {
    _selected.value = item;
    _page = 1;
    _books.clear();
    await _loadPage();
  }

  Future<void> _loadPage({bool more = false}) async {
    final source = _source.value;
    final item = _selected.value;
    if (source == null || item == null || _loading.value) return;
    _loading.value = true;
    _error.value = '';
    try {
      final page = more ? _page + 1 : 1;
      final books =
          await LegadoBookService.exploreBooks(source, item, page: page);
      _page = page;
      _hasMore = books.isNotEmpty;
      if (more) {
        _books.addAll(books);
      } else {
        _books.assignAll(books);
      }
      _books.refresh();
      if (books.isEmpty && !more) _error.value = '这个分类没有书';
    } catch (e) {
      _error.value = '$e';
    } finally {
      _loading.value = false;
    }
  }

  void _showSourcePicker() {
    final list = _explorable;
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: list.length,
          itemBuilder: (_, i) => ListTile(
            title: Text(list[i].name,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: list[i].group.isEmpty ? null : Text(list[i].group),
            trailing: list[i].url == _source.value?.url
                ? const Icon(Icons.check)
                : null,
            onTap: () {
              Navigator.of(sheetContext).pop();
              unawaited(_pickSource(list[i]));
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: const Text('发现'),
        actions: [
          IconButton(
            icon: const Icon(Icons.library_books_outlined),
            tooltip: '书源管理',
            onPressed: () => goInstant(() => const BookSourceManagePage()),
          ),
        ],
      ),
      body: Obx(() {
        final loaded = LegadoSourceService.to.loaded.value;
        final source = _source.value;
        final items = List.of(_items);
        final selected = _selected.value;
        final books = List.of(_books);
        final loading = _loading.value;
        final error = _error.value;
        if (loaded && _explorable.isEmpty) {
          return NoBookSourceHint(
            onManage: () => goInstant(() => const BookSourceManagePage()),
          );
        }
        return Column(
          children: [
            ListTile(
              leading: const Icon(Icons.source_outlined),
              title: Text(source?.name ?? '选择书源',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: source == null || source.group.isEmpty
                  ? null
                  : Text(source.group,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: const Icon(Icons.expand_more),
              onTap: _showSourcePicker,
            ),
            if (items.isNotEmpty)
              SizedBox(
                height: 44,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    final item = items[i];
                    return ChoiceChip(
                      label: Text(item.title),
                      selected: item == selected,
                      onSelected: item.url.isEmpty
                          ? null
                          : (_) => _pickItem(item),
                    );
                  },
                ),
              ),
            if (loading) const LinearProgressIndicator(),
            Expanded(
              child: books.isEmpty
                  ? Center(
                      child: Text(
                        loading ? '正在加载…' : (error.isEmpty ? '暂无书籍' : error),
                        style: TextStyle(color: AppColors.text3),
                      ),
                    )
                  : ListView.builder(
                      itemCount: books.length + (_hasMore ? 1 : 0),
                      itemBuilder: (_, i) {
                        if (i == books.length) {
                          return Padding(
                            padding: const EdgeInsets.all(16),
                            child: OutlinedButton(
                              onPressed: loading
                                  ? null
                                  : () => _loadPage(more: true),
                              child: const Text('加载更多'),
                            ),
                          );
                        }
                        return BookResultTile(book: books[i]);
                      },
                    ),
            ),
          ],
        );
      }),
    );
  }
}
