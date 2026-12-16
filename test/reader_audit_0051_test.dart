import 'package:ds_player/pages/reader/widgets/novel_page_body.dart';
import 'package:ds_player/services/book/reader_tts_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('听书空章守卫（0.0.51 审计）', () {
    test('只有标题的空章切块为空，空章连跳守卫能触发', () {
      expect(ReaderTtsService.chunkText('第一章', ''), isEmpty);
      expect(ReaderTtsService.chunkText('第一章', '。。。'), isEmpty);
    });

    test('有正文时标题仍是第一块', () {
      final chunks = ReaderTtsService.chunkText('第一章', '这是正文。');
      expect(chunks.first, '第一章');
      expect(chunks.length, 2);
    });
  });

  group('txt 划线误标（0.0.51 审计）', () {
    const style = TextStyle(fontSize: 18);
    const quote = '他说完这句话便转身离开了院子，再也没有回头看一眼。';

    bool underlined(String line) => highlightSpans(line, style, [quote])
        .any((s) => s.style?.decoration == TextDecoration.underline);

    test('常见两字组合不误标无关行', () {
      expect(underlined('他说今天天气不错，适合出门走走。'), isFalse);
      expect(underlined('一眼望去，院子里空无一人。'), isFalse);
    });

    test('精确命中仍标', () {
      expect(underlined(quote), isTrue);
    });

    test('跨行长重叠仍标', () {
      expect(underlined('夜色渐深，他说完这句话便转身离开了院子'), isTrue);
    });
  });
}
