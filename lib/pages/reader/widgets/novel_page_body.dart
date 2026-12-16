import 'package:ds_player/pages/reader/page_compositor.dart';
import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/utils/reader_theme.dart';
import 'package:material_ui/material_ui.dart';

/// 翻页模式正文（READER-UPGRADE-DESIGN.md §6.1 + 用户实锤补章题）：
/// 水平 PageView，置于固定章题（view 层 _ChapterHeader）之下——页面内
/// 边距只含三向边距（topInset/章题高由外层 Column 消费）。
/// 「左右滑动」= 默认推挤转场；「覆盖」= 离场页钉住补偿，**手势与点击
/// 分区两者完全一致**（评审实锤：禁 vertical——并列语义要求手势相同）。
class NovelPageBody extends StatelessWidget {
  const NovelPageBody({
    super.key,
    required this.controller,
    required this.pages,
    required this.settings,
    required this.palette,
    required this.cover,
    required this.onPageChanged,
    this.highlights = const [],
    this.onSelectionAction,
    this.onSelectionChanged,
  });

  final PageController controller;
  final List<ReaderPageLayout> pages;
  final NovelReaderSettings settings;
  final ReaderPalette palette;
  final bool cover;
  final ValueChanged<int> onPageChanged;
  final List<String> highlights;
  final void Function(String action, String text)? onSelectionAction;
  final ValueChanged<bool>? onSelectionChanged;

  @override
  Widget build(BuildContext context) {
    final style = PageLayoutStyle(
      fontSize: settings.fontSize,
      bold: settings.bold,
      fontFamily: settings.fontFamily,
      letterSpacing: settings.letterSpacing,
      lineHeight: settings.lineHeight,
      paraSpacing: settings.paraSpacing,
    );
    return PageView.builder(
      controller: controller,
      itemCount: pages.length,
      onPageChanged: onPageChanged,
      itemBuilder: (context, i) {
        final page = buildReaderPageContent(
          page: pages[i],
          settings: settings,
          style: style,
          textColor: palette.text,
          highlights: highlights,
          onSelectionAction: onSelectionAction,
          onSelectionChanged: onSelectionChanged,
        );
        return cover
            ? _PinnedPage(controller: controller, index: i, child: page)
            : page;
      },
    );
  }
}


/// 划线渲染 span：只标命中文字本身（旧版整行 backgroundColor
/// 把一整行刷黄）；quote 跨行时按前缀/后缀重叠与整行包含
/// 判定，重排（字号/边距变）后划线不消失。
/// 模糊判定必须强证据：旧版 2 字重叠/2 字整行包含就标，
/// 「他说」这类常见组合让整章大面积误标下划线。整行被
/// quote 包含须整行够长；跨行重叠须够长且占 quote 比例
/// 足够，宁可跨行首尾零星几字漏标，不误标无关行。
List<TextSpan> highlightSpans(
    String text, TextStyle style, List<String> highlights) {
  final ranges = <(int, int)>[];
  for (final q in highlights) {
    if (q.isEmpty) continue;
    var found = false;
    var from = 0;
    while (true) {
      final at = text.indexOf(q, from);
      if (at < 0) break;
      found = true;
      ranges.add((at, at + q.length));
      from = at + q.length;
    }
    if (found) continue;
    final trimmed = text.trim();
    if (trimmed.length >= 8 && q.contains(trimmed)) {
      final at = text.indexOf(trimmed);
      ranges.add((at, at + trimmed.length));
      continue;
    }
    // 跨行：本行尾 = quote 头，或本行头 = quote 尾
    final minOverlap = q.length < 8 ? q.length : 8;
    for (var n = text.length < q.length ? text.length : q.length;
        n >= minOverlap;
        n--) {
      // 重叠太短相对 quote 太小 = 常见词组巧合，不标
      if (n * 5 < q.length * 2) break;
      if (text.endsWith(q.substring(0, n))) {
        ranges.add((text.length - n, text.length));
        break;
      }
      if (text.startsWith(q.substring(q.length - n))) {
        ranges.add((0, n));
        break;
      }
    }
  }
  if (ranges.isEmpty) return [TextSpan(text: text, style: style)];
  ranges.sort((a, b) => a.$1.compareTo(b.$1));
  final hlStyle = style.copyWith(
    decoration: TextDecoration.underline,
    decorationColor: const Color(0xFFE8A100),
    decorationThickness: 2.5,
  );
  final spans = <TextSpan>[];
  var pos = 0;
  for (final (start, end) in ranges) {
    if (end <= pos) continue;
    final from = start < pos ? pos : start;
    if (from > pos) {
      spans.add(TextSpan(text: text.substring(pos, from), style: style));
    }
    spans.add(TextSpan(text: text.substring(from, end), style: hlStyle));
    pos = end;
  }
  if (pos < text.length) {
    spans.add(TextSpan(text: text.substring(pos), style: style));
  }
  return spans;
}

/// 单页行盒渲染（PageView 与仿真翻页层共用同一份视觉，改样式两处一致）。
Widget buildReaderPageContent({
  required ReaderPageLayout page,
  required NovelReaderSettings settings,
  required PageLayoutStyle style,
  required Color textColor,
  List<String> highlights = const [],
  void Function(String action, String text)? onSelectionAction,
  ValueChanged<bool>? onSelectionChanged,
}) {
  return LayoutBuilder(
    builder: (context, cons) {
      // 版心居中：横屏屏宽超过排版版心（640/双页1100）时旧版
      // 文字贴左、右边一大片空白（版心左偏）；与 view 层排版
      // contentW 同式算宽并居中
      final media = MediaQuery.sizeOf(context);
      final maxW =
          (settings.dualPage && media.width > media.height)
              ? 1100.0
              : 640.0;
      final contentW =
          (cons.maxWidth - 2 * settings.pageMargin).clamp(80.0, maxW);
      return Padding(
        padding: EdgeInsets.fromLTRB(
          settings.pageMargin,
          settings.vMarginTop,
          settings.pageMargin,
          settings.vMarginBottom + 4,
        ),
        child: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: contentW,
            child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in page.lines)
          line.isImage
              ? ReaderContentImage(
                  url: line.imageUrl,
                  style: line.imageStyle,
                  height: line.height,
                )
              : line.isBlank
                  ? SizedBox(height: line.height)
                  : SelectableText.rich(
                  TextSpan(
                    children: highlightSpans(
                      line.text,
                      style.textStyle(color: textColor),
                      highlights,
                    ),
                  ),
                  maxLines: 1,
                  onSelectionChanged: (selection, _) =>
                      onSelectionChanged?.call(!selection.isCollapsed),
                  textDirection: TextDirection.ltr,
                  contextMenuBuilder: (menuContext, editableState) {
                    final selection =
                        editableState.textEditingValue.selection;
                    final selected =
                        selection.isValid && !selection.isCollapsed
                            ? line.text.substring(
                                selection.start
                                    .clamp(0, line.text.length),
                                selection.end.clamp(0, line.text.length),
                              )
                            : '';
                    return AdaptiveTextSelectionToolbar(
                      anchors: editableState.contextMenuAnchors,
                      children: [
                        for (final (label, action) in const [
                          ('划线', 'highlight'),
                          ('笔记', 'note'),
                          ('查词', 'lookup'),
                          ('复制', 'copy'),
                        ])
                          TextButton(
                            onPressed: selected.isEmpty
                                ? null
                                : () {
                                    editableState.hideToolbar();
                                    onSelectionAction?.call(action, selected);
                                  },
                            child: Text(label),
                          ),
                      ],
                    );
                  },
                ),
        ],
            ),
          ),
        ),
      );
    },
  );
}

/// cover 转场补偿：PageView 默认「推挤」（两页一起动）。给**离场页**
/// （pageOffset ∈ (-1, 0)，正向左滑出）按偏移反向 TranslateX 钉在原位，
/// 入场页自右侧滑入盖过它——经典 parallax 补偿（设计稿 §6.1，~20 行）。
class _PinnedPage extends StatelessWidget {
  const _PinnedPage({
    required this.controller,
    required this.index,
    required this.child,
  });

  final PageController controller;
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, child) {
        var dx = 0.0;
        if (controller.hasClients && controller.position.haveDimensions) {
          final delta = (controller.page ?? 0) - index;
          if (delta < 0 && delta > -1) {
            dx = delta * controller.position.viewportDimension;
          }
        }
        return Transform.translate(offset: Offset(dx, 0), child: child);
      },
      child: child,
    );
  }
}

/// 正文插图（在线书 imageStyle）：FULL 满版心宽、TEXT 行内小图、
/// 默认居中限宽；翻页模式传排版预留高，滚动模式自适应比例。
/// 加载失败显示占位框不塌版。
class ReaderContentImage extends StatelessWidget {
  const ReaderContentImage({
    super.key,
    required this.url,
    required this.style,
    this.height,
  });

  final String url;
  final LegadoImageStyle style;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final image = Image.network(
      url,
      fit: BoxFit.contain,
      headers: const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
                '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      },
      loadingBuilder: (_, child, progress) => progress == null
          ? child
          : const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
      errorBuilder: (_, _, _) => const Center(
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Icon(Icons.broken_image_outlined, size: 28),
        ),
      ),
    );
    final boxed = switch (style) {
      LegadoImageStyle.full => SizedBox(width: double.infinity, child: image),
      LegadoImageStyle.text => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 160),
            child: image,
          ),
        ),
      LegadoImageStyle.standard => Center(
          child: FractionallySizedBox(widthFactor: 0.85, child: image),
        ),
    };
    return height == null
        ? boxed
        : SizedBox(height: height, width: double.infinity, child: boxed);
  }
}
