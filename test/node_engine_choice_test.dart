import 'package:ds_player/services/qjs_plugin/node_engine_client.dart'
    show NodeEngineChoice;
import 'package:flutter_test/flutter_test.dart';

/// Node 兜底引擎记忆判定：记住的源下次直接走 Node，api 变更失效，
/// 同名源跨接口（api 不同）不串。
void main() {
  group('NodeEngineChoice.matches', () {
    test('指纹一致才算记住', () {
      final table = {
        'cat1': NodeEngineChoice.fingerprintOf('http://x/cat.js'),
      };
      expect(
          NodeEngineChoice.matches(table, 'cat1', 'http://x/cat.js'), isTrue);
      expect(NodeEngineChoice.matches(table, 'cat1', 'http://y/cat.js'),
          isFalse);
      expect(
          NodeEngineChoice.matches(table, 'other', 'http://x/cat.js'), isFalse);
      expect(NodeEngineChoice.matches(const {}, 'cat1', 'http://x/cat.js'),
          isFalse);
    });

    test('本地路径 api 同样按指纹判定', () {
      const api = '/storage/emulated/0/cmplayer pro/spider/js/某源.js';
      final table = {'local_js_某源': NodeEngineChoice.fingerprintOf(api)};
      expect(NodeEngineChoice.matches(table, 'local_js_某源', api), isTrue);
      expect(
        NodeEngineChoice.matches(
            table, 'local_js_某源', '/storage/emulated/0/other/某源.js'),
        isFalse,
      );
    });
  });
}
