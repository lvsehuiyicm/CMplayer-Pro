import 'dart:async' show unawaited;

import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/pages/book/book_widgets.dart';
import 'package:ds_player/services/book/book_cover_service.dart';
import 'package:ds_player/services/book/legado_webview.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 手动换封面（xu 2026-12-16）：按书名/作者在已导入书源里
/// 搜封面候选，点一张下载缓存套用；搜不到如实说，保留书脊。
/// [onPick] 返回是否套用成功（书架落盘/详情回填各走各的）。
class BookCoverPage extends StatefulWidget {
  const BookCoverPage({
    super.key,
    required this.name,
    required this.author,
    required this.onPick,
  });

  final String name;
  final String author;
  final Future<bool> Function(
    BookCoverCandidate candidate,
    LegadoWebViewCancelToken? cancelToken,
  ) onPick;

  @override
  State<BookCoverPage> createState() => _BookCoverPageState();
}

class _BookCoverPageState extends State<BookCoverPage> {
  final _loading = true.obs;
  final _list = RxList<BookCoverCandidate>();
  String _applying = '';
  LegadoWebViewCancelToken? _token;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _token?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    _token?.cancel();
    final token = LegadoWebViewCancelToken();
    _token = token;
    _loading.value = true;
    try {
      final list = await BookCoverService.candidates(
        widget.name,
        widget.author,
        want: 12,
        budget: const Duration(seconds: 45),
        cancelToken: token,
      );
      _list.assignAll(list);
    } catch (_) {
      _list.clear();
    } finally {
      _loading.value = false;
    }
  }

  Future<void> _pick(BookCoverCandidate c) async {
    if (_applying.isNotEmpty) return;
    setState(() => _applying = c.coverUrl);
    var ok = false;
    try {
      ok = await widget.onPick(c, _token);
    } catch (_) {
      ok = false;
    } finally {
      // 异常也清遮罩（审计小项：以前抛错遮罩不消失）
      if (mounted) setState(() => _applying = '');
    }
    if (!mounted) return;
    if (ok) {
      SmartDialog.showToast('封面已换好');
      Get.back();
    } else {
      SmartDialog.showToast('这张下载失败，换一张试试');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(
        title: Text('换封面 · ${widget.name}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '重新搜',
            onPressed: _load,
          ),
        ],
      ),
      body: Obx(() {
        final loading = _loading.value;
        final list = List.of(_list);
        if (loading && list.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 14),
                Text('正在书源里找封面…',
                    style: TextStyle(color: BookTheme.text3)),
              ],
            ),
          );
        }
        if (list.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                '已导入的书源里没找到这本书的封面，先保留书脊；'
                '导入更多书源后再来换',
                textAlign: TextAlign.center,
                style: TextStyle(color: BookTheme.text2, height: 1.6),
              ),
            ),
          );
        }
        return GridView.builder(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            crossAxisSpacing: 14,
            mainAxisSpacing: 16,
            childAspectRatio: 0.58,
          ),
          itemCount: list.length,
          itemBuilder: (_, i) {
            final c = list[i];
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _pick(c),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          BookCover(coverUrl: c.coverUrl, title: c.bookName),
                          if (_applying == c.coverUrl)
                            const ColoredBox(
                              color: Color(0x66000000),
                              child: Center(
                                child: CircularProgressIndicator(),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    [c.author, c.sourceName]
                        .where((s) => s.isNotEmpty)
                        .join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 11, color: BookTheme.text3),
                  ),
                ],
              ),
            );
          },
        );
      }),
    );
  }
}
