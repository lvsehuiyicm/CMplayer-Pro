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

/// 书籍发现（0.0.52 按书源包，xu 看图定）：先列启用的
/// 书源包，点哪个包只看该包的源，不混；包内有发现分类
/// 的源点开看分类 chips，无发现分类的标明并点进搜书
/// （以前无发现分类的源被全滤掉、空态误报没书源）。
/// 顶部搜索框过滤包/源，输入后出「按书名/作者搜」入口。
class BookExplorePage extends StatefulWidget {
  const BookExplorePage({super.key});

  @override
  State<BookExplorePage> createState() => _BookExplorePageState();
}

class _BookExplorePageState extends State<BookExplorePage> {
  final _query = ''.obs;

  /// 当前打开的包 id；null = 包列表
  final _openPackId = RxnString();
  final _expandedKey = RxnString();
  final _loadingKey = RxnString();
  final _errors = RxMap<String, String>();
  final _cache = <String, List<LegadoExploreItem>>{};
  final _searchCtrl = TextEditingController();
  // 退出页面取消在飞的发现加载，不再退出后弹浏览器
  final _token = LegadoWebViewCancelToken();

  void _openPack(String packId) {
    _openPackId.value = packId;
    _expandedKey.value = null;
    _searchCtrl.clear();
    _query.value = '';
  }

  void _closePack() {
    _openPackId.value = null;
    _expandedKey.value = null;
    _searchCtrl.clear();
    _query.value = '';
  }

  static const _packColors = [
    Color(0xFF16A35A),
    Color(0xFFF58C1E),
    Color(0xFF466EE6),
    Color(0xFF9650C8),
    Color(0xFF0E9594),
    Color(0xFFD64570),
  ];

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
        child: Row(
          children: [
            Expanded(
              child: Text(
                '这个书源没有发现分类',
                style: TextStyle(fontSize: 13, color: BookTheme.text3),
              ),
            ),
            TextButton(
              onPressed: () => unawaited(goInstant(
                () => BookSearchPage(source: source),
              )),
              child: const Text('在这个源里搜书'),
            ),
          ],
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
    return Obx(() {
      final svc = LegadoSourceService.to;
      final loaded = svc.loaded.value;
      final query = _query.value.trim().toLowerCase();
      final expanded = _expandedKey.value;
      final openId = _openPackId.value;
      // 同步段读 Rx 完成依赖注册（展开体读 loading/errors）
      _loadingKey.value;
      _errors.length;
      final packs = svc.packs;
      final openPack = openId == null ? null : svc.packById(openId);
      return PopScope(
        canPop: openPack == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _closePack();
        },
        child: Scaffold(
          backgroundColor: BookTheme.scaffoldColor,
          body: SafeArea(
            bottom: false,
            child: !loaded
                ? const Center(child: CircularProgressIndicator())
                : svc.sources.isEmpty
                    ? NoBookSourceHint(
                        onManage: () => goInstant(
                          () => const BookSourceManagePage(),
                        ),
                      )
                    : svc.enabled.isEmpty
                        ? NoBookSourceHint(
                            message: '书源都停用了（或整包停用），'
                                '去书源管理开启就能搜书看书',
                            buttonLabel: '去开启书源',
                            onManage: () => goInstant(
                              () => const BookSourceManagePage(),
                            ),
                          )
                        : openPack == null
                            ? _packList(packs, query)
                            : _packDetail(openPack, query, expanded),
          ),
        ),
      );
    });
  }

  Widget _searchField(String hint) {
    return Padding(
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
          hintText: hint,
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
    );
  }

  Widget _searchBookEntry() {
    final kw = _query.value.trim();
    return Column(
      children: [
        ListTile(
          leading:
              Icon(Icons.menu_book_outlined, color: BookTheme.text2),
          title: Text(
            '按书名/作者搜「$kw」',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 15, color: BookTheme.text1),
          ),
          subtitle: const Text('在全部启用书源里搜这本书'),
          trailing: Icon(Icons.chevron_right, color: BookTheme.text3),
          onTap: () => unawaited(goInstant(
            () => BookSearchPage(initialKeyword: kw),
          )),
        ),
        const Divider(height: 1, indent: 16),
      ],
    );
  }

  /// 包列表：只列启用的包（整包开着且包内有启用源），
  /// 搜索框按包名或包内源名/分组过滤包。
  Widget _packList(List<LegadoSourcePack> packs, String query) {
    final enabledPacks = packs
        .where((p) => p.packEnabled && p.effectiveCount > 0)
        .toList();
    final visible = query.isEmpty
        ? enabledPacks
        : enabledPacks.where((p) {
            if (p.name.toLowerCase().contains(query)) return true;
            return p.sources.any(
              (s) =>
                  s.effectiveEnabled &&
                  (s.name.toLowerCase().contains(query) ||
                      s.group.toLowerCase().contains(query)),
            );
          }).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _searchField('搜书名、作者，或找书源包'),
        if (query.isNotEmpty) _searchBookEntry(),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: Text(
            '书源包（点哪个看哪个）',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: BookTheme.text1,
            ),
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    '没有匹配的书源包',
                    style: TextStyle(color: BookTheme.text3),
                  ),
                )
              : ListView.builder(
                  key: ValueKey('packs-$query'),
                  padding: const EdgeInsets.fromLTRB(10, 2, 10, 16),
                  itemCount: visible.length,
                  itemBuilder: (_, i) {
                    final pack = visible[i];
                    final color = pack.id.isEmpty
                        ? const Color(0xFF969696)
                        : _packColors[i % _packColors.length];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: InkWell(
                        onTap: () => _openPack(pack.id),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 44,
                                height: 44,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: color,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: const Text(
                                  '包',
                                  style: TextStyle(
                                    fontSize: 18,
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
                                    // 包名原样占一整行、字体小一点，
                                    // 一行放不下自动换行显示全
                                    Text(
                                      pack.name,
                                      softWrap: true,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: BookTheme.text1,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            pack.explorableCount > 0
                                                ? '${pack.effectiveCount} 个 · '
                                                    '${pack.explorableCount} 个有分类'
                                                : '${pack.effectiveCount} 个 · '
                                                    '无分类，可搜书',
                                            maxLines: 1,
                                            overflow:
                                                TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              color: BookTheme.text3,
                                            ),
                                          ),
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

  /// 包内源列表：只看这个包启用着的源，有发现分类的
  /// 点开看分类，无发现分类的标明并点进搜书。
  Widget _packDetail(
    LegadoSourcePack pack,
    String query,
    String? expanded,
  ) {
    final enabledSources =
        pack.sources.where((s) => s.effectiveEnabled).toList();
    // 有发现分类的排前面（稳定分区，不打乱包内原序）
    final ordered = [
      ...enabledSources.where((s) => s.explorable),
      ...enabledSources.where((s) => !s.explorable),
    ];
    final sources = query.isEmpty
        ? ordered
        : ordered
            .where(
              (s) =>
                  s.name.toLowerCase().contains(query) ||
                  s.group.toLowerCase().contains(query),
            )
            .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Text(
            pack.name,
            softWrap: true,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: BookTheme.text1,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 16, 0),
          child: TextButton.icon(
            onPressed: _closePack,
            icon: const Icon(Icons.chevron_left, size: 20),
            label: const Text('返回书源包'),
          ),
        ),
        _searchField('找这个包里的书源'),
        if (query.isNotEmpty) _searchBookEntry(),
        Expanded(
          child: sources.isEmpty
              ? Center(
                  child: Text(
                    enabledSources.isEmpty
                        ? '这个包里的源都停用了，去书源管理开启'
                        : '没有匹配的书源',
                    style: TextStyle(color: BookTheme.text3),
                  ),
                )
              : ListView.builder(
                  key: ValueKey('sources-${pack.id}-$query'),
                  itemCount: sources.length,
                  itemBuilder: (_, i) {
                    final source = sources[i];
                    final isOpen = source.key == expanded;
                    final subtitle = [
                      if (source.group.isNotEmpty) source.group,
                      source.explorable
                          ? '点开看发现分类'
                          : '无发现分类 · 点进这个源搜书',
                    ].join(' · ');
                    return Column(
                      key: ValueKey(source.key),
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
                          subtitle: Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Icon(
                            isOpen
                                ? Icons.expand_less
                                : Icons.chevron_right,
                            color: BookTheme.text3,
                          ),
                          onTap: () {
                            if (source.explorable) {
                              unawaited(_toggle(source));
                            } else {
                              // 点源进这个源：只搜它，不进全部源搜索
                              unawaited(goInstant(
                                () => BookSearchPage(source: source),
                              ));
                            }
                          },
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
