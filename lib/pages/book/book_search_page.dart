import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';

import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/pages/book/book_source_manage_page.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍搜索：启用书源并发搜，结果逐源出现，可取消。
class BookSearchPage extends StatefulWidget {
  const BookSearchPage({super.key});

  @override
  State<BookSearchPage> createState() => _BookSearchPageState();
}

class _BookSearchPageState extends State<BookSearchPage> {
  final _keyword = TextEditingController();
  final _results = RxList<LegadoBook>();
  final _searching = false.obs;
  final _done = 0.obs;
  final _total = 0.obs;
  bool _cancelled = false;
  int _runId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(LegadoSourceService.to.ensureLoaded());
  }

  @override
  void dispose() {
    _cancelled = true;
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final kw = _keyword.text.trim();
    if (kw.isEmpty) return;
    await LegadoSourceService.to.ensureLoaded();
    final run = ++_runId;
    _cancelled = false;
    _results.clear();
    _done.value = 0;
    _total.value = LegadoSourceService.to.searchable.length;
    _searching.value = true;
    try {
      await LegadoBookService.searchAll(
        kw,
        isCancelled: () => _cancelled || run != _runId,
        onProgress: (done, total) {
          if (run == _runId) {
            _done.value = done;
            _total.value = total;
          }
        },
        onBatch: (books) {
          if (run != _runId) return;
          _results..addAll(books)..refresh();
        },
      );
    } finally {
      if (run == _runId) _searching.value = false;
    }
  }

  void _cancel() {
    _cancelled = true;
    _searching.value = false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: AppBar(
        toolbarHeight: 48,
        title: const Text('搜书'),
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
                    decoration: const InputDecoration(hintText: '书名或作者'),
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
                  searching
                      ? '正在搜 $done/$total 个书源，已找到 $count 本…'
                      : '搜完 $total 个书源，共 $count 本',
                  style: TextStyle(fontSize: 12, color: AppColors.text3),
                ),
              ),
            );
          }),
          Expanded(
            child: Obx(() {
              final loaded = LegadoSourceService.to.loaded.value;
              final hasSource =
                  LegadoSourceService.to.searchable.isNotEmpty;
              final results = List.of(_results);
              final searching = _searching.value;
              if (loaded && !hasSource) {
                return NoBookSourceHint(
                  onManage: () =>
                      goInstant(() => const BookSourceManagePage()),
                );
              }
              if (results.isEmpty) {
                return Center(
                  child: Text(
                    searching ? '正在搜索…' : '输入书名，点搜索',
                    style: TextStyle(color: AppColors.text3),
                  ),
                );
              }
              return ListView.builder(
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
