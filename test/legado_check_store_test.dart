import 'package:ds_player/services/book/legado_check_store.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('校验结果保留', () {
    test('存了能读回、删源清记录、重开从盘读', () async {
      final backend = <String, String>{};
      LegadoCheckStore.debugSetTestBackend(backend);
      LegadoCheckStore.save(
        'pack:a\nhttps://x.com',
        const LegadoCheckRecord(
          ok: false,
          reason: '搜索失败',
          ms: 123,
          checkedAtMs: 1000,
        ),
      );
      await LegadoCheckStore.flushAsync();
      expect(backend[SettingBoxKey.legadoCheckResults], isNotNull);
      // 模拟重启：清内存从后端读
      LegadoCheckStore.debugSetTestBackend(backend);
      final rec = LegadoCheckStore.recordFor('pack:a\nhttps://x.com');
      expect(rec?.ok, isFalse);
      expect(rec?.reason, '搜索失败');
      expect(rec?.checkedAtMs, 1000);
      LegadoCheckStore.removeKeys(['pack:a\nhttps://x.com']);
      await LegadoCheckStore.flushAsync();
      expect(LegadoCheckStore.recordFor('pack:a\nhttps://x.com'), isNull);
      LegadoCheckStore.debugSetTestBackend(null);
    });
  });
}
