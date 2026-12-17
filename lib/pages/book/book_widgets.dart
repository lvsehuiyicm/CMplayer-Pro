import 'dart:io' show File;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_info_page.dart';
import 'package:ds_player/services/book/legado_http.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:material_ui/material_ui.dart';

/// 无封面书脊卡（xu 2026-12-15 照阅读）：书脊面 + 书名居中，
/// 左侧一道装订线。底色走 BookTheme 与背景同色调（主题设置
/// 换色调/换应用主题都跟着变），不再固定绿色。封面加载失败
/// 也回落到它，不再是灰图标/单字块。
class BookSpineCover extends StatelessWidget {
  const BookSpineCover({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BookTheme.revision,
      builder: (context, _, _) => SizedBox.expand(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [BookTheme.spineTop, BookTheme.spineBottom],
            ),
          ),
          child: Stack(
            children: [
              Positioned(
                left: 5,
                top: 0,
                bottom: 0,
                child: SizedBox(
                  width: 1,
                  child: ColoredBox(
                    color: BookTheme.isDark
                        ? const Color(0x33FFFFFF)
                        : const Color(0x33000000),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                child: Center(
                  child: Text(
                    title,
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      fontWeight: FontWeight.w600,
                      color: BookTheme.spineText,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 书籍封面：有封面显示真封面，没有/加载失败显示书脊卡。
/// 本地文件状态只在 init/didUpdate 查一次，build 不查盘
/// （审计小项：列表滚动每帧 statSync）。
class BookCover extends StatefulWidget {
  const BookCover({super.key, required this.coverUrl, required this.title});

  final String coverUrl;
  final String title;

  @override
  State<BookCover> createState() => _BookCoverState();
}

class _BookCoverState extends State<BookCover> {
  File? _file;
  String _fileKey = '';

  @override
  void initState() {
    super.initState();
    _resolveFile();
  }

  @override
  void didUpdateWidget(BookCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl) _resolveFile();
  }

  void _resolveFile() {
    _file = null;
    _fileKey = '';
    final coverUrl = widget.coverUrl;
    if (!coverUrl.startsWith('file://')) return;
    String path;
    try {
      path = Uri.parse(coverUrl).toFilePath();
    } catch (_) {
      path = coverUrl.substring(7);
    }
    final file = File(path);
    try {
      if (!file.existsSync() || file.lengthSync() < 100) return;
      final stat = file.statSync();
      _file = file;
      _fileKey =
          '$path|${stat.size}|${stat.modified.microsecondsSinceEpoch}';
    } catch (_) {
      _file = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final coverUrl = widget.coverUrl;
    final title = widget.title;
    if (coverUrl.isEmpty) return BookSpineCover(title: title);
    // 本地封面直读文件（0.0.44 定罪）：封面在应用私有目录
    // novels/<key>/cover.*，T4Image 走网关 /file 代理，而网关
    // 前缀闸门只放行公共区，私有路径一律 403 → 导入提取成功
    // 也全显书脊。file:// 不经网关，Image.file 直读；
    // key 带大小+修改时间，手动换同格式封面立即刷新。
    if (coverUrl.startsWith('file://')) {
      final file = _file;
      if (file == null) return BookSpineCover(title: title);
      return Image.file(
        file,
        key: ValueKey(_fileKey),
        fit: BoxFit.cover,
        cacheWidth: 320,
        errorBuilder: (_, _, _) => BookSpineCover(title: title),
      );
    }
    // legado 选项地址 ,{headers:{...}}：拆裸地址+选项头，
    // 整串喂图片加载会被编码成假地址（审计严重项）
    final (bare, option) = LegadoHttp.splitOption(coverUrl);
    final optHeaders = option['headers'];
    // 不传 fallbackTitle：T4Image 失败时它优先于 placeholder
    // 显示单字彩色块，书籍失败要回落书脊卡（全书名）。
    return T4Image(
      bare,
      fit: BoxFit.cover,
      cacheWidth: 320,
      headers: optHeaders is Map
          ? {
              for (final e in optHeaders.entries)
                e.key.toString(): e.value.toString(),
            }
          : const {},
      placeholder: BookSpineCover(title: title),
    );
  }
}

/// 搜索/发现结果一行：封面 + 书名/作者/简介，点进详情。
class BookResultTile extends StatelessWidget {
  const BookResultTile({super.key, required this.book});

  final LegadoBook book;

  @override
  Widget build(BuildContext context) {
    final sub = [
      if (book.author.isNotEmpty) book.author,
      if (book.kind.isNotEmpty) book.kind,
      if (book.lastChapter.isNotEmpty) book.lastChapter,
    ].join(' · ');
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          width: 48,
          height: 66,
          child: BookCover(coverUrl: book.coverUrl, title: book.name),
        ),
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              book.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 15, color: BookTheme.text1),
            ),
          ),
          BookTypeBadge(source: book.source),
        ],
      ),
      subtitle: Text(
        book.intro.isNotEmpty ? '$sub\n${book.intro}' : sub,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: BookTheme.text3),
      ),
      isThreeLine: book.intro.isNotEmpty,
      onTap: () => goInstant(() => BookInfoPage(book: book)),
    );
  }
}

/// 非小说类型徽标（漫画/音频/文件/视频）：小说不显示，
/// 搜索/发现/详情共用，一眼分清点开是读、听、看还是下载。
class BookTypeBadge extends StatelessWidget {
  const BookTypeBadge({super.key, required this.source});

  final LegadoSource source;

  @override
  Widget build(BuildContext context) {
    if (source.isNovel) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(left: 6),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: BookTheme.text3),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        source.typeLabel,
        style: TextStyle(fontSize: 10, color: BookTheme.text3),
      ),
    );
  }
}

/// 无书源引导（搜索/发现共用）。
class NoBookSourceHint extends StatelessWidget {
  const NoBookSourceHint({
    super.key,
    required this.onManage,
    this.message = '还没有书源，先导入书源包就能搜书看书',
    this.buttonLabel = '去导入书源',
  });

  final VoidCallback onManage;

  /// 真没源才说没书源；源都在但都停用/不能搜时
  /// 调用方传实话，不误报（0.0.52）
  final String message;
  final String buttonLabel;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.library_books_outlined,
                size: 52, color: BookTheme.text3),
            const SizedBox(height: 14),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 15, color: BookTheme.text2),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: onManage,
              child: Text(buttonLabel),
            ),
          ],
        ),
      ),
    );
  }
}

/// 小开关（xu 2026-12-17）：书源包/源列表的开关做小，
/// 高度和旁边铅笔/垃圾桶图标一样高（20），不再一大坨。
/// 视觉 36x20，点按区上下各垫 10 好点；开=深绿带对勾
/// 圆点靠右，关=灰底圆点靠左，状态一眼清。
class BookSmallSwitch extends StatelessWidget {
  const BookSmallSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      toggled: value,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: 36,
            height: 20,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: value
                  ? const Color(0xFF1F5E54)
                  : const Color(0xFFB9C2C7),
              borderRadius: BorderRadius.circular(10),
            ),
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 160),
              alignment:
                  value ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: 16,
                height: 16,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: Color(0xFFFFFFFF),
                  shape: BoxShape.circle,
                ),
                child: value
                    ? const Icon(
                        Icons.check,
                        size: 11,
                        color: Color(0xFF1F5E54),
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
