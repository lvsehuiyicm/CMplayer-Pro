import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_theme.dart';

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/book/book_source_manage_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍搜索：启用书源并发搜，结果逐源出现，可取消。
/// [initialKeyword] 非空时打开即按书名/作者自动搜（发现页入口）。
/// [source] 非空时只搜这个源（发现页点进某个源，xu
/// 2026-12-17：点源应该进去这个书源，不是全部源搜索）。
class BookSearchPage extends StatefulWidget {
  const BookSearchPage({super.key, this.initialKeyword = '', this.source});

  final String initialKeyword;
  final LegadoSource? source;

  @override
  State<BookSearchPage> createState() => _BookSearchPageState();
}

class _BookSearchPageState extends State<BookSearchPage> {
  final _keyword = TextEditingController();
  final _results = RxList<LegadoBook>();
  final _searching = false.obs;
  final _stopped = false.obs;
  final _done = 0.obs;
  final _total = 0.obs;
  bool _cancelled = false;
  int _runId = 0;
  // 本轮取消令牌：停止/新搜索/退出真断底层
  LegadoWebViewCancelToken? _runToken;
  final _seenKeys = <String>{};
  String _kw = '';
  final _scroll = ScrollController();
  final _history = RxList<String>(Pref.bookSearchHistory);
  final _error = ''.obs;

  @override
  void initState() {
    super.initState();
    unawaited(LegadoSourceService.to.ensureLoaded());
    final kw = widget.initialKeyword.trim();
    if (kw.isNotEmpty) {
      _keyword.text = kw;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_search());
      });
    }
  }

  @override
  void dispose() {
    _cancelled = true;
    _runToken?.cancel();
    _scroll.dispose();
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final kw = _keyword.text.trim();
    if (kw.isEmpty) return;
    _kw = kw;
    _history.assignAll(Pref.addBookSearchHistory(kw));
    // 先占轮次再等加载：加载期间退出/再搜，旧轮次醒来
    // 直接作废，不在退出后重启搜索（审计中等项）
    final run = ++_runId;
    _runToken?.cancel();
    final token = LegadoWebViewCancelToken();
    _runToken = token;
    _cancelled = false;
    _stopped.value = false;
    await LegadoSourceService.to.ensureLoaded();
    if (!mounted || run != _runId || _cancelled) return;
    _seenKeys.clear();
    _results.clear();
    _error.value = '';
    _done.value = 0;
    final only = widget.source;
    _total.value =
        only == null ? LegadoSourceService.to.searchable.length : 1;
    _searching.value = true;
    try {
      if (only != null) {
        // 只搜点进来的这个源：单源允许开浏览器过登录/验证码
        try {
          final books = await LegadoBookService.searchOne(
            only,
            kw,
            interactive: true,
            isCancelled: () => _cancelled || run != _runId,
            cancelToken: token,
          );
          if (run == _runId && !_cancelled) {
            _results
              ..assignAll(books)
              ..sort(_byRelevance)
              ..refresh();
            if (books.isEmpty) _error.value = '这个书源没有搜到「$kw」';
          }
        } catch (e) {
          if (run == _runId && !_cancelled) {
            _error.value = '这个书源搜失败：$e';
          }
        }
        _done.value = 1;
        return;
      }
      await LegadoBookService.searchAll(
        kw,
        // 批量搜书抑制可见浏览器，逐源弹页会拦死搜索
        interactive: false,
        isCancelled: () => _cancelled || run != _runId,
        cancelToken: token,
        onProgress: (done, total) {
          if (run == _runId) {
            _done.value = done;
            _total.value = total;
          }
        },
        onBatch: (books) {
          if (run != _runId) return;
          // 同名排最前（Pro 0.0.28，xu：搜的不是想要的）：
          // 每批到货重排，滚动位置保持不动不跳
          final offset = _scroll.hasClients ? _scroll.offset : 0.0;
          // 跨批去重：同源同书地址只进一次（不同源同名保留）
          final fresh = [
            for (final b in books)
              if (_seenKeys.add(
                '${b.source.key}|${b.bookUrl.isEmpty ? '${b.name}|${b.author}' : b.bookUrl}',
              ))
                b,
          ];
          if (fresh.isEmpty) return;
          _results
            ..addAll(fresh)
            ..sort(_byRelevance)
            ..refresh();
          if (offset > 0) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (_scroll.hasClients) {
                _scroll.jumpTo(offset.clamp(
                    0, _scroll.position.maxScrollExtent));
              }
            });
          }
        },
      );
    } finally {
      if (run == _runId) _searching.value = false;
    }
  }

  static String _norm(String v) =>
      v.toLowerCase().replaceAll(RegExp(r'[\s《》〈〉「」『』【】（）()·・:：,，.。!！?？\-—_~～]'), '');

  /// 相关度：书名一模一样 > 书名开头 > 书名包含 >
  /// 作者一模一样 > 作者包含 > 其他；同档短名优先
  int _rank(LegadoBook b) {
    final kw = _norm(_kw);
    final name = _norm(b.name);
    final author = _norm(b.author);
    if (kw.isEmpty) return 5;
    if (name == kw) return 0;
    if (name.startsWith(kw)) return 1;
    if (name.contains(kw)) return 2;
    if (author == kw) return 3;
    if (author.contains(kw)) return 4;
    return 5;
  }

  int _byRelevance(LegadoBook a, LegadoBook b) {
    final r = _rank(a).compareTo(_rank(b));
    if (r != 0) return r;
    final len = _norm(a.name).length.compareTo(_norm(b.name).length);
    return len != 0 ? len : a.name.compareTo(b.name);
  }

  /// 搜索记录（Pro 0.0.30）：没搜时显示，点一条直接再搜，
  /// 叉删单条，右上清空全部
  Widget _historyView() {
    return Obx(() {
      final history = List<String>.of(_history);
      if (history.isEmpty) {
        return Center(
          child: Text('输入书名，点搜索',
              style: TextStyle(color: BookTheme.text3)),
        );
      }
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Row(
            children: [
              Text('搜索记录',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: BookTheme.text2)),
              const Spacer(),
              TextButton(
                onPressed: () {
                  Pref.clearBookSearchHistory();
                  _history.clear();
                },
                child: const Text('清空'),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final kw in history)
                InputChip(
                  label: Text(kw),
                  onPressed: () {
                    _keyword.text = kw;
                    unawaited(_search());
                  },
                  onDeleted: () {
                    Pref.removeBookSearchHistory(kw);
                    _history.remove(kw);
                  },
                ),
            ],
          ),
        ],
      );
    });
  }

  void _cancel() {
    _cancelled = true;
    _runToken?.cancel();
    _searching.value = false;
    _stopped.value = true;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: Text(
          widget.source == null ? '搜书' : widget.source!.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.library_books_outlined),
            tooltip: '书源管理',
            onPressed: () => goInstant(() => const BookSourceManagePage()),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: ClearableTextField(
                    controller: _keyword,
                    decoration: InputDecoration(
                        hintText: widget.source == null
                            ? '书名、作者或粘贴书籍链接'
                            : '在这个书源里搜书名、作者'),
                    onSubmitted: (_) => _search(),
                  ),
                ),
                const SizedBox(width: 10),
                Obx(() => _searching.value
                    ? OutlinedButton(
                        onPressed: _cancel, child: const Text('停止'))
                    : FilledButton(
                        onPressed: _search, child: const Text('搜索'))),
              ],
            ),
          ),
          Obx(() {
            final searching = _searching.value;
            final stopped = _stopped.value;
            final done = _done.value;
            final total = _total.value;
            final count = _results.length;
            if (!searching && total == 0) {
              return const SizedBox.shrink();
            }
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  widget.source != null
                      ? searching
                          ? '正在这个书源里搜，已找到 $count 本…'
                          : stopped
                              ? '已停止，找到 $count 本'
                              : '在这个书源里搜完，共 $count 本'
                      : searching
                          ? '正在搜 $done/$total 个书源，已找到 $count 本…'
                          : stopped
                              ? '已停止：搜了 $done/$total 个书源，找到 $count 本'
                              : '搜完 $total 个书源，共 $count 本',
                  style: TextStyle(fontSize: 12, color: BookTheme.text3),
                ),
              ),
            );
          }),
          Expanded(
            child: Obx(() {
              final loaded = LegadoSourceService.to.loaded.value;
              final svc = LegadoSourceService.to;
              final only = widget.source;
              final hasSource =
                  only == null ? svc.searchable.isNotEmpty : only.searchable;
              final error = _error.value;
              final results = List.of(_results);
              final searching = _searching.value;
              if (loaded && !hasSource) {
                // 真没源才引导导入；源都在但停用/无搜索
                // 规则说实话，不误报没书源
                if (only != null) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        '这个书源没有搜索规则，搜不了书',
                        style: TextStyle(color: BookTheme.text3),
                      ),
                    ),
                  );
                }
                return NoBookSourceHint(
                  message: svc.sources.isEmpty
                      ? '还没有书源，先导入书源包就能搜书看书'
                      : svc.enabled.isEmpty
                          ? '书源都停用了（或整包停用），'
                              '去书源管理开启就能搜书'
                          : '启用着的书源都没有搜索规则，'
                              '去书源管理换个包或开启别的源',
                  buttonLabel:
                      svc.sources.isEmpty ? '去导入书源' : '去书源管理',
                  onManage: () =>
                      goInstant(() => const BookSourceManagePage()),
                );
              }
              if (results.isEmpty) {
                if (error.isNotEmpty && !searching) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(error,
                          style: TextStyle(color: BookTheme.text3)),
                    ),
                  );
                }
                if (searching) {
                  return Center(
                    child: Text('正在搜索…',
                        style: TextStyle(color: BookTheme.text3)),
                  );
                }
                return _historyView();
              }
              return ListView.builder(
                controller: _scroll,
                itemCount: results.length,
                itemBuilder: (_, i) => BookResultTile(book: results[i]),
              );
            }),
          ),
        ],
      ),
    );
  }
}
