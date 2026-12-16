import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:flutter/widgets.dart'
    show
        Color,
        FontWeight,
        Size,
        TextDirection,
        TextPainter,
        TextPosition,
        TextSpan,
        TextStyle;

/// 翻页排版器（docs/reader/READER-UPGRADE-DESIGN.md §6.2）：贪心逐行填充，
/// 纯逻辑无 UI 依赖、可单测。仅全屏沉浸运行（内嵌恒滚动，§6.1.1）。
///
/// 行盒渲染取舍（设计稿定案留痕）：逐行独立 Text 渲染会失去西文 justify
/// （中文 CJK 满行无影响）；源生态以中文为主，接受此取舍。
/// 性能口径：5000 字章 ≈ 10–30 页同步排版 < 50ms（首版同步；`ponytail:`
/// 真机实测拖滑条卡帧再迁 compute isolate，compose 接口签名不变可平移）。

/// 行盒：单行文本（isBlank=false）或空占位盒（空行/段间距，isBlank=true）
/// 或正文插图盒（imageUrl 非空，imageStyle 定宽高语义）
class ReaderLineBox {
  /// 行文本；isBlank/图片盒时为 ''
  final String text;

  /// 盒高（文本行 = TextPainter lineMetrics.height；占位盒 = 显式高度）
  final double height;

  final bool isBlank;
  final String imageUrl;
  final LegadoImageStyle imageStyle;

  const ReaderLineBox(
    this.text,
    this.height, {
    this.isBlank = false,
    this.imageUrl = '',
    this.imageStyle = LegadoImageStyle.standard,
  });

  bool get isImage => imageUrl.isNotEmpty;
}

/// 一页 = 行盒列表（自上而下依次渲染）
class ReaderPageLayout {
  final List<ReaderLineBox> lines;
  const ReaderPageLayout(this.lines);
}

/// 排版样式参数（指纹的一部分）
class PageLayoutStyle {
  final double fontSize;
  final bool bold;
  final String fontFamily;
  final double letterSpacing;
  final double lineHeight;
  final double paraSpacing;

  const PageLayoutStyle({
    required this.fontSize,
    required this.bold,
    required this.fontFamily,
    required this.letterSpacing,
    required this.lineHeight,
    required this.paraSpacing,
  });

  /// 正文渲染样式（排版与渲染必须同参，否则行切分与绘制不一致；
  /// [color] 由渲染层传色板字色，排版阶段不传）
  TextStyle textStyle({Color? color}) => TextStyle(
        fontSize: fontSize,
        fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
        fontFamily: fontFamily.isEmpty ? null : fontFamily,
        letterSpacing: letterSpacing,
        height: lineHeight,
        color: color,
      );
}

/// 分页排版器 + 指纹 LRU 缓存（3 章）。
/// 指纹 = 样式参数 + 版心尺寸 + 章内容 hash：任一变化（拖滑条/旋转/翻章）
/// 即失效重排，命中即复用（模式切换/参数回调保位依赖缓存稳定）。
abstract final class PageCompositor {
  static final Map<String, List<ReaderPageLayout>> _cache = {};
  static const int _cacheMax = 3;

  static String _key(PageLayoutStyle s, Size viewport, String content) =>
      '${s.fontSize}|${s.bold}|${s.fontFamily}|${s.letterSpacing}'
      '|${s.lineHeight}|${s.paraSpacing}'
      '|${viewport.width.toStringAsFixed(1)}x${viewport.height.toStringAsFixed(1)}'
      '|${content.hashCode}';

  static List<ReaderPageLayout> compose({
    required String content,
    required PageLayoutStyle style,
    required Size viewport,
  }) {
    if (viewport.width <= 0 || viewport.height <= 0) {
      return const [ReaderPageLayout([])];
    }
    final key = _key(style, viewport, content);
    final hit = _cache[key];
    if (hit != null) return hit;
    final pages = _compose(content, style, viewport);
    while (_cache.length >= _cacheMax) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = pages;
    return pages;
  }

  /// 清缓存（测试隔离用；生产按指纹自然失效）
  static void clearCache() => _cache.clear();

  static List<ReaderPageLayout> _compose(
      String content, PageLayoutStyle style, Size viewport) {
    final paragraphs = content.isEmpty
        ? const <String>['（本章暂无正文）']
        : content.split('\n');
    final tp = TextPainter(
      textDirection: TextDirection.ltr,
      maxLines: null,
    );
    final pages = <List<ReaderLineBox>>[<ReaderLineBox>[]];
    var current = pages.first;
    var y = 0.0;
    final paraSpacing = style.fontSize * style.paraSpacing;

    void newPage() {
      current = <ReaderLineBox>[];
      pages.add(current);
      y = 0;
    }

    void addBlank(double h) {
      if (h <= 0) return;
      // 页首不放空行（评审修正）：空行恰跨页界/章首空行留在新页开头
      // 只是无意义的空隙（滚动模式无页概念不受影响）
      if (current.isEmpty && pages.length > 1) return;
      if (y + h > viewport.height && current.isNotEmpty) newPage();
      current.add(ReaderLineBox('', h, isBlank: true));
      y += h;
    }

    for (final para in paragraphs) {
      final trimmed = para.trim();
      // 空行 = 一个行高的占位（与滚动模式渲染语义一致，不受 paraSpacing 影响）
      if (trimmed.isEmpty) {
        addBlank(style.fontSize * style.lineHeight);
        continue;
      }
      // 正文插图占位：按 imageStyle 预留盒高（真实比例未知，
      // 渲染 contain 装进盒内不溢出）；放不下整盒换页
      final image = LegadoContentImage.decodeLine(trimmed);
      if (image != null) {
        final (url, imageStyle) = image;
        var h = switch (imageStyle) {
          LegadoImageStyle.full => viewport.width * 0.75,
          LegadoImageStyle.text => style.fontSize * style.lineHeight * 3,
          LegadoImageStyle.standard => viewport.width * 0.6,
        };
        if (h > viewport.height) h = viewport.height;
        if (y + h > viewport.height && current.isNotEmpty) newPage();
        current.add(ReaderLineBox(
          '',
          h,
          imageUrl: url,
          imageStyle: imageStyle,
        ));
        y += h;
        if (paraSpacing > 0 && y + paraSpacing <= viewport.height) {
          addBlank(paraSpacing);
        }
        continue;
      }
      tp
        ..text = TextSpan(text: para, style: style.textStyle())
        ..layout(maxWidth: viewport.width);
      final metrics = tp.computeLineMetrics();
      if (metrics.isEmpty) continue;
      // 逐行切分：getLineBoundary(行首偏移) 返回该行 TextRange；
      // 用上一行 end 作下一行行首（含 emoji/代理对时边界按字素簇安全）
      var cursor = 0;
      for (var i = 0; i < metrics.length; i++) {
        final lineH = metrics[i].height;
        // 行放不下且当前页非空 → 开新页（单行超页高的极端视口下不换页防死循环）
        if (y + lineH > viewport.height && current.isNotEmpty) newPage();
        final range = tp.getLineBoundary(TextPosition(offset: cursor));
        // 空范围守卫（边界行/空白折叠）：至少推进一字防死循环
        final end = range.end > cursor ? range.end : cursor + 1;
        current.add(ReaderLineBox(
            para.substring(range.start.clamp(0, para.length),
                end.clamp(0, para.length)),
            lineH));
        cursor = end;
        y += lineH;
      }
      // 段尾间距占位（超页尾时丢弃——间距属于段尾装饰，不值得为它换页）
      if (paraSpacing > 0 && y + paraSpacing <= viewport.height) {
        addBlank(paraSpacing);
      }
    }
    tp.dispose();
    return [
      for (final p in pages) ReaderPageLayout(List.unmodifiable(p)),
    ];
  }
}
