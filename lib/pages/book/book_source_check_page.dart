import 'dart:async' show TimeoutException, unawaited;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:ds_player/common/widgets/confirm.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/services/book/legado_book_service.dart';
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/services/book/legado_media.dart';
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

/// 书源校验（xu 2026-12-15 定、12-16 升级全链路）：把全部
/// 书源逐个真测一遍——搜书（都市无果换修仙）/发现首分类
/// → 第一本详情 → 目录（小说至少 3 章、其余至少 1 章，
/// 文件源无目录但有下载地址也算过）→ 正文按类型判定
/// （小说至少 200 字、漫画至少 1 张图、音频/视频提取到
/// 媒体地址或正文非空、文件有下载地址或正文非空），
/// 全通才算可用（能搜不能读的源也测出来）。并发限流 + 单源
/// 总超时，进度实时显示。测完列出不可用源，删除与否由
/// 用户点选（删选中 / 删全部不可用 / 保留），不自动删。
class BookSourceCheckPage extends StatefulWidget {
  const BookSourceCheckPage({super.key});

  @override
  State<BookSourceCheckPage> createState() => _BookSourceCheckPageState();
}

class _BookSourceCheckPageState extends State<BookSourceCheckPage> {
  static const _concurrency = 5;
  static const _stageTimeout = Duration(seconds: 15);
  static const _totalTimeout = Duration(seconds: 45);
  static const _keywords = ['都市', '修仙'];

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

  /// 真测一个源（全链路）：搜书/发现 → 详情 → 目录 →
  /// 正文按类型判定，全通才可用。原因按阶段写清（搜索/
  /// 发现/详情/目录/正文哪一步断的），供用户判断删不删。
  Future<_CheckResult> _checkOne(LegadoSource source) async {
    final watch = Stopwatch()..start();
    _CheckResult done(bool ok, String reason) =>
        _CheckResult(source, ok, reason, watch.elapsedMilliseconds);
    var stage = '搜索';
    try {
      return await _checkChain(source, (v) => stage = v)
          .timeout(_totalTimeout)
          .then((reason) => done(reason == null, reason ?? '全链路通'))
          .onError<TimeoutException>(
              (_, _) => done(false, '$stage超时（全链路）'));
    } catch (e) {
      final msg = e.toString().replaceAll('\n', ' ');
      final short = msg.length > 32 ? '${msg.substring(0, 32)}…' : msg;
      return done(false, '$stage失败：$short');
    }
  }

  /// 全链路本体：通返回 null，断在哪步返回带阶段的原因。
  Future<String?> _checkChain(
    LegadoSource source,
    void Function(String) setStage,
  ) async {
    // 1 搜书：先用源自带校验关键词 checkKeyWord（精确书名，
    // 可能直达详情），无果换都市/修仙；不可搜索走发现首分类
    setStage('搜索');
    var books = <LegadoBook>[];
    if (source.searchable) {
      final keywords = <String>{
        if (source.checkKeyWord.trim().isNotEmpty)
          source.checkKeyWord.trim(),
        ..._keywords,
      };
      for (final kw in keywords) {
        books = await LegadoBookService.searchOne(source, kw)
            .timeout(_stageTimeout);
        if (books.isNotEmpty) break;
      }
      if (books.isEmpty) return '搜索无结果';
    } else if (source.explorable) {
      setStage('发现');
      final items = await LegadoBookService.exploreItems(source)
          .timeout(_stageTimeout);
      final first = items.where((e) => e.url.isNotEmpty).firstOrNull;
      if (first == null) return '发现无分类';
      books = await LegadoBookService.exploreBooks(source, first)
          .timeout(_stageTimeout);
      if (books.isEmpty) return '发现无结果';
    } else {
      return '无搜索/发现规则';
    }
    final book = books.firstWhere(
      (b) => b.bookUrl.isNotEmpty,
      orElse: () => books.first,
    );
    if (book.bookUrl.isEmpty) return '搜索结果无书地址';
    // 2 详情
    setStage('详情');
    await LegadoBookService.fetchInfo(book).timeout(_stageTimeout);
    // 3 目录：小说至少 3 章、其余类型至少 1 章（卷不算）；
    // 文件源无目录但详情有下载地址，直接算全链路通
    setStage('目录');
    var readable = const <LegadoChapter>[];
    try {
      final chapters =
          await LegadoBookService.fetchToc(book).timeout(_stageTimeout);
      readable = chapters.where((c) => !c.isVolume).toList();
    } catch (_) {
      if (source.isFile && book.downloadUrls.isNotEmpty) return null;
      rethrow;
    }
    final minChapters = source.isNovel ? 3 : 1;
    if (readable.length < minChapters) {
      if (source.isFile && book.downloadUrls.isNotEmpty) return null;
      return '目录只有 ${readable.length} 章';
    }
    // 4 正文按类型判定：试多章（首章常是公告/序章），任一章过
    setStage('正文');
    if (source.isFile && book.downloadUrls.isNotEmpty) return null;
    final tries = <int>{
      0,
      1,
      2,
      readable.length ~/ 2,
    }.where((i) => i < readable.length);
    var best = 0;
    var sawContent = false;
    for (final i in tries) {
      try {
        final text = await LegadoBookService.fetchContent(
          source,
          book,
          readable[i],
          i,
        ).timeout(_stageTimeout);
        if (text.trim().isNotEmpty) sawContent = true;
        if (source.isComic) {
          if (extractImageUrls(text).isNotEmpty) return null;
        } else if (source.isAudio || source.isVideo) {
          // 提取到媒体地址算通；正文非空也算（脚本打开播放
          // 页那类正文里没有直链，不能误判不可用）
          if (extractMediaUrl(text, type: source.type) != null ||
              LegadoContentImage.strip(text).trim().isNotEmpty) {
            return null;
          }
        } else if (source.isFile) {
          if (extractMediaUrl(text, type: source.type) != null ||
              text.trim().isNotEmpty) {
            return null;
          }
        } else {
          final len = LegadoContentImage.strip(text)
              .replaceAll(RegExp(r'\s'), '')
              .length;
          if (len > best) best = len;
          if (len >= 200) return null;
        }
      } catch (_) {
        // 这章拉不到换下一章试，全试完再判
      }
    }
    if (source.isComic) return sawContent ? '正文无图片' : '正文为空';
    if (!source.isNovel) return sawContent ? '正文无媒体地址' : '正文为空';
    return best == 0 ? '正文为空' : '正文太短（最长 $best 字）';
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
                  '每个源全链路真测：搜书→详情→目录→正文，'
                  '全通才算可用；源多时要等一会，不可用的不会'
                  '自动删，测完由你选删哪些。',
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
