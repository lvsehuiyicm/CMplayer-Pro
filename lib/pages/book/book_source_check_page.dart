import 'dart:async' show TimeoutException, unawaited;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 单个书源校验结果：可用 / 不可用（带原因与耗时）
class _CheckResult {
  const _CheckResult(this.source, this.ok, this.reason, this.ms);

  final LegadoSource source;
  final bool ok;
  final String reason;
  final int ms;
}

/// 书源校验（xu 2026-12-15）：把全部书源逐个真测一遍——
/// 可搜索的真搜一次关键词，只有发现的真拉一次发现书单；
/// 并发限流 + 单源超时，进度实时显示。测完列出不可用源，
/// 删除与否由用户点选（删选中 / 删全部不可用 / 保留），
/// 不自动删任何源。
class BookSourceCheckPage extends StatefulWidget {
  const BookSourceCheckPage({super.key});

  @override
  State<BookSourceCheckPage> createState() => _BookSourceCheckPageState();
}

class _BookSourceCheckPageState extends State<BookSourceCheckPage> {
  static const _concurrency = 8;
  static const _timeout = Duration(seconds: 12);
  static const _keyword = '都市';

  bool _running = false;
  bool _cancelled = false;
  bool _finished = false;
  int _done = 0;
  int _total = 0;
  final _results = <_CheckResult>[];

  /// 不可用源里勾选待删的 key 集（测出即默认勾上，可取消）
  final _selected = <String>{};

  LegadoSourceService get _svc => LegadoSourceService.to;

  List<_CheckResult> get _bad => _results.where((r) => !r.ok).toList();
  int get _okCount => _results.where((r) => r.ok).length;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _cancelled = true;
    super.dispose();
  }

  Future<void> _start() async {
    await _svc.ensureLoaded();
    if (!mounted) return;
    final sources = List<LegadoSource>.of(_svc.sources);
    setState(() {
      _running = true;
      _cancelled = false;
      _finished = false;
      _done = 0;
      _total = sources.length;
      _results.clear();
      _selected.clear();
    });
    var next = 0;
    Future<void> worker() async {
      while (!_cancelled) {
        final i = next++;
        if (i >= sources.length) return;
        final result = await _checkOne(sources[i]);
        if (!mounted) return;
        setState(() {
          _done++;
          _results.add(result);
          if (!result.ok) _selected.add(result.source.key);
        });
      }
    }

    await Future.wait([for (var i = 0; i < _concurrency; i++) worker()]);
    if (!mounted) return;
    setState(() {
      _running = false;
      _finished = !_cancelled;
    });
  }

  /// 真测一个源：可搜索真搜、只有发现真拉书单，都没有
  /// 规则直接判不可用。返回空结果也算不可用（搜不到书
  /// 的源留着没用），原因写清供用户判断删不删。
  Future<_CheckResult> _checkOne(LegadoSource source) async {
    final watch = Stopwatch()..start();
    _CheckResult done(bool ok, String reason) =>
        _CheckResult(source, ok, reason, watch.elapsedMilliseconds);
    try {
      if (source.type != 0) return done(false, '非小说源');
      if (source.searchable) {
        final books = await LegadoBookService.searchOne(source, _keyword)
            .timeout(_timeout);
        return books.isNotEmpty
            ? done(true, '搜到 ${books.length} 本')
            : done(false, '搜索无结果');
      }
      if (source.explorable) {
        final items = await LegadoBookService.exploreItems(source)
            .timeout(_timeout);
        final first = items.where((e) => e.url.isNotEmpty).firstOrNull;
        if (first == null) return done(false, '发现无分类');
        final books = await LegadoBookService.exploreBooks(source, first)
            .timeout(_timeout);
        return books.isNotEmpty
            ? done(true, '发现有 ${books.length} 本')
            : done(false, '发现无结果');
      }
      return done(false, '无搜索/发现规则');
    } on TimeoutException {
      return done(false, '超时');
    } catch (e) {
      final msg = e.toString().replaceAll('\n', ' ');
      return done(false, msg.length > 40 ? '${msg.substring(0, 40)}…' : msg);
    }
  }

  Future<void> _delete(List<LegadoSource> targets, String label) async {
    if (targets.isEmpty) return;
    final ok = await confirmAction(
      context,
      content: '确定$label ${targets.length} 个书源？删掉后要重新导入才能回来',
      confirmText: '删除',
    );
    if (!ok || !mounted) return;
    final removed = await _svc.removeMany(targets);
    if (!mounted) return;
    final keys = {for (final t in targets) t.key};
    setState(() {
      _results.removeWhere((r) => keys.contains(r.source.key));
      _selected.removeAll(keys);
    });
    SmartDialog.showToast('已删除 $removed 个书源');
  }

  @override
  Widget build(BuildContext context) {
    final bad = _bad;
    return Scaffold(
      backgroundColor: BookTheme.scaffoldColor,
      appBar: AppBar(toolbarHeight: 48, title: const Text('书源校验')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _total == 0
                      ? '还没有书源'
                      : _running
                      ? '正在校验 $_done/$_total，可用 $_okCount，不可用 ${bad.length}'
                      : _finished
                      ? '校验完成：共 $_total 个，可用 $_okCount 个，不可用 ${bad.length} 个'
                      : '已停止：测了 $_done/$_total，可用 $_okCount，不可用 ${bad.length}',
                  style: TextStyle(fontSize: 14, color: BookTheme.text1),
                ),
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: _total == 0 ? 0 : _done / _total,
                  minHeight: 6,
                ),
                const SizedBox(height: 4),
                Text(
                  '每个源真搜一次「$_keyword」验证，源多时要等一会；'
                  '不可用的不会自动删，测完由你选删哪些。',
                  style: TextStyle(fontSize: 12, color: BookTheme.text3),
                ),
              ],
            ),
          ),
          Expanded(
            child: bad.isEmpty
                ? Center(
                    child: Text(
                      _running ? '暂时还没有测出不可用的源' : '没有不可用的源',
                      style: TextStyle(color: BookTheme.text3),
                    ),
                  )
                : ListView.builder(
                    itemCount: bad.length,
                    itemBuilder: (context, i) {
                      final r = bad[i];
                      final checked = _selected.contains(r.source.key);
                      return CheckboxListTile(
                        value: checked,
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            _selected.add(r.source.key);
                          } else {
                            _selected.remove(r.source.key);
                          }
                        }),
                        title: Text(
                          r.source.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: BookTheme.text1),
                        ),
                        subtitle: Text(
                          '${r.reason} · ${r.ms}ms · ${r.source.url}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.danger,
                          ),
                        ),
                      );
                    },
                  ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: _running
                  ? OutlinedButton(
                      onPressed: () => setState(() => _cancelled = true),
                      child: const Text('停止校验'),
                    )
                  : Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () => Get.back<void>(),
                            child: const Text('保留'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: OutlinedButton(
                            onPressed: _selected.isEmpty
                                ? null
                                : () => unawaited(
                                    _delete(
                                      [
                                        for (final r in bad)
                                          if (_selected.contains(r.source.key))
                                            r.source,
                                      ],
                                      '删除选中的',
                                    ),
                                  ),
                            child: Text('删选中 ${_selected.length}'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton(
                            onPressed: bad.isEmpty
                                ? null
                                : () => unawaited(
                                    _delete(
                                      [for (final r in bad) r.source],
                                      '删除全部不可用的',
                                    ),
                                  ),
                            child: const Text('删全部不可用'),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
