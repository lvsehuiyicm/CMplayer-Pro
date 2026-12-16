import 'package:ds_player/services/book/legado_http.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pro 0.0.47 真 WebView：地址选项 webView 的各种写法
/// （样本 188 源含弯引号/单引号）都要认出来走渲染，
/// 选项解析不能误伤 body 里的弯引号内容。
void main() {
  group('splitOption webView 选项解析', () {
    test('标准 JSON 写法', () {
      final (url, option) = LegadoHttp.splitOption(
        'https://a.com/list,{"webView":true}',
      );
      expect(url, 'https://a.com/list');
      expect(option['webView'], true);
      expect(LegadoHttp.isWebViewOption(option), isTrue);
    });

    test('弯引号值写法', () {
      final (url, option) = LegadoHttp.splitOption(
        'https://a.com/list,{webView:“true”}',
      );
      expect(url, 'https://a.com/list');
      expect(option['webView'], 'true');
      expect(LegadoHttp.isWebViewOption(option), isTrue);
    });

    test('弯引号键写法', () {
      final (url, option) = LegadoHttp.splitOption(
        'https://a.com/list,{“webView”:true}',
      );
      expect(url, 'https://a.com/list');
      expect(LegadoHttp.isWebViewOption(option), isTrue);
    });

    test('单引号写法', () {
      final (url, option) = LegadoHttp.splitOption(
        "https://a.com/list,{'webView': true}",
      );
      expect(url, 'https://a.com/list');
      expect(option['webView'], true);
      expect(LegadoHttp.isWebViewOption(option), isTrue);
    });

    test('webView 带 webJs 一起保留', () {
      final (_, option) = LegadoHttp.splitOption(
        'https://a.com/list,{"webView":true,'
        '"webJs":"document.cookie"}',
      );
      expect(LegadoHttp.isWebViewOption(option), isTrue);
      expect(option['webJs'], 'document.cookie');
    });

    test('body 里合法弯引号不被归一改动', () {
      final (_, option) = LegadoHttp.splitOption(
        'https://a.com/search,{"method":"POST",'
        '"body":"他说“好”"}',
      );
      expect(option['method'], 'POST');
      expect(option['body'], '他说“好”');
      expect(LegadoHttp.isWebViewOption(option), isFalse);
    });

    test('无选项原样返回', () {
      final (url, option) =
          LegadoHttp.splitOption('https://a.com/list?page=1');
      expect(url, 'https://a.com/list?page=1');
      expect(option, isEmpty);
      expect(LegadoHttp.isWebViewOption(option), isFalse);
    });

    test('选项解不出来整串原样返回', () {
      const raw = 'https://a.com/list,{webView:}';
      final (url, option) = LegadoHttp.splitOption(raw);
      expect(url, raw);
      expect(option, isEmpty);
    });
  });

  group('isWebViewOption 判定', () {
    test('真值写法都认', () {
      for (final v in [true, 'true', 'TRUE', ' true ', '“true”', 1]) {
        expect(
          LegadoHttp.isWebViewOption({'webView': v}),
          isTrue,
          reason: '$v 应判为 webView',
        );
      }
    });

    test('假值/缺失不认', () {
      for (final option in <Map<String, dynamic>>[
        {},
        {'webView': false},
        {'webView': 'false'},
        {'webView': ''},
        {'webView': 0},
        {'webView': null},
        {'method': 'POST'},
      ]) {
        expect(
          LegadoHttp.isWebViewOption(option),
          isFalse,
          reason: '$option 不应判为 webView',
        );
      }
    });
  });
}
