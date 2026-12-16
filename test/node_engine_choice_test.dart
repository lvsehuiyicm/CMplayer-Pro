import 'dart:convert' show utf8;

import 'package:crypto/crypto.dart' as crypto;
import 'package:ds_player/services/qjs_plugin/node_engine_client.dart'
    show NodeEngineChoice;
import 'package:ds_player/services/qjs_plugin/qjs_spider_client.dart'
    show QjsSpiderClient;
import 'package:flutter_test/flutter_test.dart';

/// Node 兜底引擎记忆判定：记住的源下次直接走 Node；api/ext 变更
/// 失效；同名源跨接口（api 不同）各自记忆互不覆盖；旧版单键
/// 条目仅 ext 为空时认。
void main() {
  group('NodeEngineChoice.matches', () {
    test('复合键指纹一致才算记住', () {
      final fp = NodeEngineChoice.fingerprintOf('http://x/cat.js', 'ext1');
      final table = {'cat1\n$fp': fp};
      expect(
          NodeEngineChoice.matches(table, 'cat1', 'http://x/cat.js', 'ext1'),
          isTrue);
      expect(
          NodeEngineChoice.matches(table, 'cat1', 'http://y/cat.js', 'ext1'),
          isFalse);
      expect(
          NodeEngineChoice.matches(table, 'other', 'http://x/cat.js', 'ext1'),
          isFalse);
      expect(NodeEngineChoice.matches(const {}, 'cat1', 'http://x/cat.js'),
          isFalse);
    });

    test('ext 变更指纹失效（旧版指纹不含 ext 会误认）', () {
      final fp = NodeEngineChoice.fingerprintOf('http://x/cat.js', 'ext1');
      final table = {'cat1\n$fp': fp};
      expect(
          NodeEngineChoice.matches(table, 'cat1', 'http://x/cat.js', 'ext2'),
          isFalse);
      expect(NodeEngineChoice.matches(table, 'cat1', 'http://x/cat.js'),
          isFalse);
    });

    test('同名源跨接口两份记忆并存不覆盖', () {
      final fpA = NodeEngineChoice.fingerprintOf('http://a/cat.js');
      final fpB = NodeEngineChoice.fingerprintOf('http://b/cat.js');
      final table = {'cat1\n$fpA': fpA, 'cat1\n$fpB': fpB};
      expect(NodeEngineChoice.matches(table, 'cat1', 'http://a/cat.js'),
          isTrue);
      expect(NodeEngineChoice.matches(table, 'cat1', 'http://b/cat.js'),
          isTrue);
    });

    test('旧版单键条目：ext 为空认、ext 非空不认', () {
      final legacy =
          crypto.sha1.convert(utf8.encode('http://x/cat.js')).toString();
      final table = {'cat1': legacy};
      expect(NodeEngineChoice.matches(table, 'cat1', 'http://x/cat.js'),
          isTrue);
      expect(
          NodeEngineChoice.matches(table, 'cat1', 'http://x/cat.js', 'ext1'),
          isFalse);
    });

    test('本地路径 api 同样按指纹判定', () {
      const api = '/storage/emulated/0/cmplayer pro/spider/js/某源.js';
      final fp = NodeEngineChoice.fingerprintOf(api);
      final table = {'local_js_某源\n$fp': fp};
      expect(NodeEngineChoice.matches(table, 'local_js_某源', api), isTrue);
      expect(
        NodeEngineChoice.matches(
            table, 'local_js_某源', '/storage/emulated/0/other/某源.js'),
        isFalse,
      );
    });
  });

  // 审计严重项：语义空（{"list":[]}/错误页）曾被误记 Node 跑通、
  // 永久直走 Node 拿空。记住判据必须是语义非空。
  group('QjsSpiderClient.isSemanticallyEmptyResult', () {
    bool empty(String method, String r) =>
        QjsSpiderClient.isSemanticallyEmptyResult(method, r);

    test('list 方法：空 list/错误对象/错误页文本都算空', () {
      expect(empty('search', '{"list":[]}'), isTrue);
      expect(empty('search', '{"list":[],"pagecount":0}'), isTrue);
      expect(empty('category', '{"code":404,"msg":"not found"}'), isTrue);
      expect(empty('detail', '<html><body>403 Forbidden</body></html>'),
          isTrue);
      expect(empty('search', '服务暂时不可用'), isTrue);
      expect(empty('search', ''), isTrue);
      expect(empty('search', '{}'), isTrue);
      expect(empty('search', '{"list":[{}]}'), isTrue);
      expect(empty('search', '{"list":[{"vod_id":"","vod_name":""}]}'),
          isTrue);
    });

    test('list 方法：有带标识条目算非空', () {
      expect(
          empty('search', '{"list":[{"vod_id":"1","vod_name":"三体"}]}'),
          isFalse);
      expect(empty('detail', '{"list":[{"vod_play_url":"第1集\$http://x"}]}'),
          isFalse);
    });

    test('home：有分类算非空，只有 filters 算空', () {
      expect(
          empty('home',
              '{"class":[{"type_id":"1","type_name":"电影"}],"list":[]}'),
          isFalse);
      expect(empty('home', '{"class":[],"list":[],"filters":{"1":[]}}'),
          isTrue);
      expect(empty('homeVod', '{"list":[{"vod_id":"9"}]}'), isFalse);
    });

    test('play：认 url/urls，空 url 算空', () {
      expect(empty('play', '{"parse":0,"url":""}'), isTrue);
      expect(empty('play', '{"parse":1}'), isTrue);
      expect(empty('play', '{"parse":0,"url":"http://x/a.m3u8"}'), isFalse);
      expect(empty('play', '{"parse":0,"urls":["高清","http://x/a.m3u8"]}'),
          isFalse);
      expect(empty('play', '{"parse":0,"urls":[]}'), isTrue);
    });
  });
}
