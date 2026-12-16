import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_search_page.dart';
import 'package:ds_player/pages/book/book_source_manage_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍发现（xu 2026-12-15 照阅读录屏）：顶部搜索框过滤书源
/// 列表；输入后下方先出「按书名/作者搜」入口（xu 2026-12-16：
/// 不光能搜源，还要按书名和作者也能搜），点它或按键盘搜索键
/// 进搜书页自动搜；下方启用书源逐行（>），点一个源原地展开
/// 它的发现分类 chips，点 chip 进书单页。
class BookExplorePage extends StatefulWidget {
  const BookExplorePage({super.key});

  @override
  State<BookExplorePage> createState() => _BookExplorePageState();
}

class _BookExplorePageState extends State<BookExplorePage> {
  final _query = ''.obs;
  final _expandedKey = RxnString();
  final _loadingKey = RxnString();
  final _errors = RxMap<String, String>();
  final _cache = <String, List<LegadoExploreItem>>{};
  final _searchCtrl = TextEditingController();
  // 退出页面取消在飞的发现加载，不再退出后弹浏览器
  final _token = LegadoWebViewCancelToken();

  // 发现含全部类型源（漫画/音频/文件/视频行带类型徽标）
  List<LegadoSource> get _explorable =>
      LegadoSourceService.to.enabled.where((s) => s.explorable).toList();

  @override
  void initState() {
    super.initState();
    unawaited(LegadoSourceService.to.ensureLoaded());
  }

  @override
  void dispose() {
    _token.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _toggle(LegadoSource source) async {
    if (_expandedKey.value == source.key) {
      _expandedKey.value = null;
      return;
    }
    _expandedKey.value = source.key;
    if (_cache.containsKey(source.key)) return;
    await _loadItems(source);
  }

  Future<void> _loadItems(LegadoSource source) async {
    _loadingKey.value = source.key;
    _errors.remove(source.key);
    try {
      _cache[source.key] = await LegadoBookService.exploreItems(
        source,
        cancelToken: _token,
      );
    } catch (e) {
      _errors[source.key] = '$e';
    } finally {
      if (_loadingKey.value == source.key) _loadingKey.value = null;
      if (mounted) setState(() {});
    }
  }

  /// 分类分段：url 空的项是源给的分组标题，其后 chips 归该段；
  /// 没有分组标题时全部归一段（无标题）。
  List<(String, List<LegadoExploreItem>)> _groups(
    List<LegadoExploreItem> items,
  ) {
    final out = <(String, List<LegadoExploreItem>)>[];
    var title = '';
    var chips = <LegadoExploreItem>[];
    void flush() {
      if (chips.isNotEmpty || title.isNotEmpty) out.add((title, chips));
      chips = <LegadoExploreItem>[];
    }

    for (final item in items) {
      if (item.url.isEmpty) {
        flush();
        title = item.title;
      } else {
        chips.add(item);
      }
    }
    flush();
    return out;
  }

  Widget _expandedBody(LegadoSource source) {
    if (_loadingKey.value == source.key) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    final error = _errors[source.key] ?? '';
    if (error.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        child: Row(
          children: [
            Expanded(
              child: Text(
                error,
                style: TextStyle(fontSize: 13, color: BookTheme.text3),
              ),
            ),
            TextButton(
              onPressed: () => unawaited(_loadItems(source)),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    final items = _cache[source.key] ?? const <LegadoExploreItem>[];
    if (items.every((e) => e.url.isEmpty)) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        child: Text(
          '这个书源没有发现分类',
          style: TextStyle(fontSize: 13, color: BookTheme.text3),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (title, chips) in _groups(items)) ...[
            if (title.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 6),
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: BookTheme.text2,
                  ),
                ),
              ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final chip in chips)
                  ActionChip(
                    label: Text(chip.title),
                    onPressed: () => goInstant(
                      () => BookExploreListPage(source: source, item: chip),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      body: SafeArea(bottom: false, child: Obx(() {
        final loaded = LegadoSourceService.to.loaded.value;
        final query = _query.value.trim().toLowerCase();
        final expanded = _expandedKey.value;
        // 同步段读 Rx 完成依赖注册（展开体读 loading/errors）
        _loadingKey.value;
        _errors.length;
        final all = _explorable;
        if (loaded && all.isEmpty) {
          return NoBookSourceHint(
            onManage: () => goInstant(() => const BookSourceManagePage()),
          );
        }
        final sources = query.isEmpty
            ? all
            : all
                  .where(
                    (s) =>
                        s.name.toLowerCase().contains(query) ||
                        s.group.toLowerCase().contains(query),
                  )
                  .toList();
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
              child: ClearableTextField(
                controller: _searchCtrl,
                onChanged: (v) => _query.value = v,
                textInputAction: TextInputAction.search,
                onSubmitted: (v) {
                  final kw = v.trim();
                  if (kw.isNotEmpty) {
                    unawaited(goInstant(
                      () => BookSearchPage(initialKeyword: kw),
                    ));
                  }
                },
                decoration: InputDecoration(
                  hintText: '搜书源、书名或作者',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  isDense: true,
                  filled: true,
                  fillColor: BookTheme.surface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            // 按书名/作者搜书入口：输入即出现，源过滤照常在下方
            if (query.isNotEmpty)
              ListTile(
                leading: Icon(Icons.menu_book_outlined,
                    color: BookTheme.text2),
                title: Text(
                  '按书名/作者搜「${_query.value.trim()}」',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15, color: BookTheme.text1),
                ),
                subtitle: const Text('在全部启用书源里搜这本书'),
                trailing:
                    Icon(Icons.chevron_right, color: BookTheme.text3),
                onTap: () => unawaited(goInstant(
                  () => BookSearchPage(
                    initialKeyword: _query.value.trim(),
                  ),
                )),
              ),
            if (query.isNotEmpty) const Divider(height: 1, indent: 16),
            Expanded(
              child: sources.isEmpty
                  ? Center(
                      child: Text(
                        loaded ? '没有匹配的书源' : '正在加载书源…',
                        style: TextStyle(color: BookTheme.text3),
                      ),
                    )
                  : ListView.builder(
                      // 不带随展开/加载变的 key：换 key 整表重建
                      // 滚动跳顶（审计项）
                      itemCount: sources.length,
                      itemBuilder: (_, i) {
                        final source = sources[i];
                        final isOpen = source.key == expanded;
                        return Column(
                          children: [
                            ListTile(
                              title: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      source.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: BookTheme.text1,
                                      ),
                                    ),
                                  ),
                                  BookTypeBadge(source: source),
                                ],
                              ),
                              subtitle: source.group.isEmpty
                                  ? null
                                  : Text(
                                      source.group,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                              trailing: Icon(
                                isOpen
                                    ? Icons.expand_less
                                    : Icons.chevron_right,
                                color: BookTheme.text3,
                              ),
                              onTap: () => unawaited(_toggle(source)),
                            ),
                            if (isOpen) _expandedBody(source),
                            const Divider(height: 1, indent: 16),
                          ],
                        );
                      },
                    ),
            ),
          ],
        );
      })),
    );
  }
}

/// 发现分类书单：封面/书名/作者/简介列表，分页加载更多。
class BookExploreListPage extends StatefulWidget {
  const BookExploreListPage({
    super.key,
    required this.source,
    required this.item,
  });

  final LegadoSource source;
  final LegadoExploreItem item;

  @override
  State<BookExploreListPage> createState() => _BookExploreListPageState();
}

class _BookExploreListPageState extends State<BookExploreListPage> {
  final _books = RxList<LegadoBook>();
  final _loading = false.obs;
  final _error = ''.obs;
  int _page = 1;
  bool _hasMore = false;
  final _token = LegadoWebViewCancelToken();

  @override
  void initState() {
    super.initState();
    unawaited(_loadPage());
  }

  @override
  void dispose() {
    _token.cancel();
    super.dispose();
  }

  Future<void> _loadPage({bool more = false}) async {
    if (_loading.value) return;
    _loading.value = true;
    _error.value = '';
    try {
      final page = more ? _page + 1 : 1;
      final books = await LegadoBookService.exploreBooks(
        widget.source,
        widget.item,
        page: page,
        cancelToken: _token,
      );
      _page = page;
      if (more) {
        // 分页去重：同书地址/同名作者不重复进列，
        // 整页无新增视为到底（审计项）
        final seen = {
          for (final b in _books)
            b.bookUrl.isEmpty ? '${b.name}|${b.author}' : b.bookUrl,
        };
        final fresh = [
          for (final b in books)
            if (seen.add(
              b.bookUrl.isEmpty ? '${b.name}|${b.author}' : b.bookUrl,
            ))
              b,
        ];
        _hasMore = fresh.isNotEmpty;
        _books.addAll(fresh);
      } else {
        _hasMore = books.isNotEmpty;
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: Text(
          '${widget.source.name} · ${widget.item.title}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Obx(() {
        final books = List.of(_books);
        final loading = _loading.value;
        final error = _error.value;
        return Column(
          children: [
            if (loading) const LinearProgressIndicator(),
            Expanded(
              child: books.isEmpty
                  ? Center(
                      child: Text(
                        loading ? '正在加载…' : (error.isEmpty ? '暂无书籍' : error),
                        style: TextStyle(color: BookTheme.text3),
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
                                  : () => unawaited(_loadPage(more: true)),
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
