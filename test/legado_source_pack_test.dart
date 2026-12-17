import 'package:ds_player/services/book/legado_models.dart';
import 'package:flutter_test/flutter_test.dart';

LegadoSource src(
  String name,
  String url, {
  String? pack,
  bool enabled = true,
  bool packEnabled = true,
}) {
  return LegadoSource({
    'bookSourceName': name,
    'bookSourceUrl': url,
    'enabled': enabled,
    '_cmPackId': ?(pack == null ? null : legadoPackIdForName(pack)),
    '_cmPackName': ?pack,
    '_cmPackEnabled': ?(pack == null ? null : packEnabled),
  });
}

void main() {
  group('书源包名', () {
    test('文件名去扩展名成包名，名字原样不去前头', () {
      expect(
        legadoPackNameFromFileName('bookSource_全部合并待校验版.json'),
        'bookSource_全部合并待校验版',
      );
      expect(legadoPackNameFromFileName('/a/b/可用版.txt'), '可用版');
    });

    test('链接取文件名，没有文件名用域名', () {
      expect(
        legadoPackNameFromLink(
          'https://example.com/packs/%E5%8F%AF%E7%94%A8%E7%89%88.json',
        ),
        '可用版',
      );
      expect(
        legadoPackNameFromLink('https://example.com/'),
        'example.com',
      );
    });

    test('已有包名字原样显示，不自动去 bookSource_ 前头', () {
      final legacy = LegadoSource({
        'bookSourceName': '源',
        'bookSourceUrl': 'https://a.com',
        '_cmPackId': 'pack:bookSource_全部合并待校验版',
        '_cmPackName': 'bookSource_全部合并待校验版',
      });
      expect(legacy.packName, 'bookSource_全部合并待校验版');
      expect(legacy.packId, 'pack:bookSource_全部合并待校验版');
      final renamed = LegadoSource({
        'bookSourceName': '源',
        'bookSourceUrl': 'https://a.com',
        '_cmPackId': 'pack:bookSource_全部合并待校验版',
        '_cmPackName': 'bookSource_我自己的包',
      });
      expect(renamed.packName, 'bookSource_我自己的包');
    });

    test('同名包同身份，未分组身份为空', () {
      expect(legadoPackIdForName('可用版'), legadoPackIdForName(' 可用版 '));
      expect(legadoPackIdForName(legadoUngroupedPackName), '');
    });
  });

  group('书源包身份与分组', () {
    test('同源跨包身份不同，旧源键仍是地址', () {
      final a = src('全本小说网', 'https://a.com', pack: '可用版');
      final b = src('全本小说网', 'https://a.com', pack: '待校验版');
      final old = src('全本小说网', 'https://a.com');
      expect(a.key, isNot(b.key));
      expect(old.key, 'https://a.com');
      expect(old.packName, legadoUngroupedPackName);
    });

    test('整包关了源不可用，单个选择保留', () {
      final s = src('源', 'https://a.com',
          pack: '可用版', packEnabled: false);
      expect(s.enabled, isTrue);
      expect(s.effectiveEnabled, isFalse);
    });

    test('按包分组导入顺序，未分组垫底', () {
      final packs = groupLegadoPacks([
        src('旧源', 'https://old.com'),
        src('源1', 'https://1.com', pack: '可用版'),
        src('源2', 'https://2.com', pack: '待校验版'),
        src('源3', 'https://3.com', pack: '可用版', enabled: false),
      ]);
      expect(packs.map((p) => p.name),
          ['可用版', '待校验版', legadoUngroupedPackName]);
      expect(packs.first.total, 2);
      expect(packs.first.enabledCount, 1);
      expect(packs.first.effectiveCount, 1);
    });
  });
}
