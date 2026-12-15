import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/common/widgets/instant_route.dart';
import 'package:ds_player/pages/book/book_info_page.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';

/// 搜索/发现结果一行：封面 + 书名/作者/来源，点进详情。
class BookResultTile extends StatelessWidget {
  const BookResultTile({super.key, required this.book});

  final LegadoBook book;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          width: 44,
          height: 60,
          child: book.coverUrl.isEmpty
              ? ColoredBox(
                  color: AppColors.bgHover,
                  child: Icon(Icons.menu_book_outlined,
                      color: AppColors.text3),
                )
              : T4Image(book.coverUrl, fit: BoxFit.cover),
        ),
      ),
      title: Text(
        book.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 15, color: AppColors.text1),
      ),
      subtitle: Text(
        [
          if (book.author.isNotEmpty) book.author,
          book.sourceName,
          if (book.lastChapter.isNotEmpty) book.lastChapter,
        ].join(' · '),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: AppColors.text3),
      ),
      onTap: () => goInstant(() => BookInfoPage(book: book)),
    );
  }
}

/// 无书源引导（搜索/发现共用）。
class NoBookSourceHint extends StatelessWidget {
  const NoBookSourceHint({super.key, required this.onManage});

  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.library_books_outlined,
                size: 52, color: AppColors.text3),
            const SizedBox(height: 14),
            Text(
              '还没有书源，先导入书源包就能搜书看书',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 15, color: AppColors.text2),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: onManage,
              child: const Text('去导入书源'),
            ),
          ],
        ),
      ),
    );
  }
}
