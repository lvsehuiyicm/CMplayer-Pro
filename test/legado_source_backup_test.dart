import 'dart:io' show Directory, File;

import 'package:ds_player/services/book/legado_check_store.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_source_backup_service.dart';
import 'package:ds_player/services/book/legado_source_service.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:ds_player/utils/path_utils.dart' show appSupportDirPath;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

LegadoSource src(
  String name,
  String url,
  String pack, {
  bool enabled = true,
  bool packEnabled = true,
}) {
  return LegadoSource({
    'bookSourceName': name,
    'bookSourceUrl': url,
    'enabled': enabled,
    '_cmPackId': legadoPackIdForName(pack),
    '_cmPackName': pack,
    '_cmPackEnabled': packEnabled,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('legado_backup_test_');
    appSupportDirPath = temp.path;
  });

  tearDownAll(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  setUp(() {
    LegadoStateStore.resetForTest({});
    LegadoCheckStore.debugSetTestBackend({});
    final service = LegadoSourceService.to;
    service.loaded.value = true;
    service.sources
      ..clear()
      ..addAll([
        src('源一', 'https://a.com', '可用版'),
        src('源二', 'https://b.com', '可用版', enabled: false),
        src('别的源', 'https://c.com', '待校验版'),
      ]);
  });

  tearDown(() {
    LegadoCheckStore.debugSetTestBackend(null);
  });

  test('只备份勾选包，含启停登录校验，重名不覆盖', () async {
    final service = LegadoSourceService.to;
    final first = service.sources.first;
    LegadoStateStore.varsFor(first.key)
      ..['__loginInfo'] = '{"账号":"xu"}'
      ..['__loggedIn'] = '1';
    LegadoStateStore.setCookie(first.key, 'a.com', 'sid=abc');
    LegadoCheckStore.save(
      first.key,
      const LegadoCheckRecord(
        ok: true,
        reason: '',
        ms: 12,
        checkedAtMs: 1000,
      ),
    );

    final dir = Directory(path.join(temp.path, 'out'))
      ..createSync(recursive: true);
    // 预占当前及接下来几秒的同名文件，导出必须换序号
    final now = DateTime.now();
    for (var i = 0; i < 4; i++) {
      File(path.join(
        dir.path,
        LegadoSourceBackupService.backupFileName(
          now.add(Duration(seconds: i)),
        ),
      )).writeAsStringSync('旧备份$i');
    }
    final file = await LegadoSourceBackupService.exportToDir(
      dir.path,
      {legadoPackIdForName('可用版')},
    );
    expect(file.existsSync(), isTrue);
    expect(path.basename(file.path), contains(' ('));
    for (var i = 0; i < 4; i++) {
      final old = File(path.join(
        dir.path,
        LegadoSourceBackupService.backupFileName(
          now.add(Duration(seconds: i)),
        ),
      ));
      expect(old.readAsStringSync(), '旧备份$i');
    }

    final data = await LegadoSourceBackupService.readBackupFile(file);
    final sum = LegadoSourceBackupService.summarize(data);
    expect(sum.packs, 1);
    expect(sum.sources, 2);
    expect(sum.states, 1);
    expect(sum.checks, 1);
    expect(sum.packNames, '可用版');
  });

  test('合并恢复备份包整份回来，备份外包不动', () async {
    final service = LegadoSourceService.to;
    final first = service.sources.first;
    LegadoStateStore.varsFor(first.key)['__loggedIn'] = '1';
    LegadoCheckStore.save(
      first.key,
      const LegadoCheckRecord(
        ok: false,
        reason: '正文太短',
        ms: 34,
        checkedAtMs: 2000,
      ),
    );
    final data = await LegadoSourceBackupService.buildBackupData(
      {legadoPackIdForName('可用版')},
    );

    // 当前状态改坏：停用、登录和校验结果都没了
    first.enabled = false;
    LegadoStateStore.clearSource(first.key);
    LegadoCheckStore.removeKeys([first.key]);

    final (total, added, updated) =
        await LegadoSourceBackupService.restore(data, replace: false);
    expect((total, added, updated), (2, 0, 2));
    expect(service.sources.length, 3);
    expect(service.byUrl('https://c.com')?.packName, '待校验版');
    expect(service.byUrl('https://a.com')?.enabled, isTrue);
    expect(
      LegadoStateStore.varsFor(first.key)['__loggedIn'],
      '1',
    );
    expect(LegadoCheckStore.recordFor(first.key)?.reason, '正文太短');
  });

  test('覆盖恢复整份换成备份，旧源登录校验一起清', () async {
    final service = LegadoSourceService.to;
    final other = service.sources.last;
    LegadoStateStore.varsFor(other.key)['__loggedIn'] = '1';
    LegadoCheckStore.save(
      other.key,
      const LegadoCheckRecord(
        ok: true,
        reason: '',
        ms: 1,
        checkedAtMs: 3000,
      ),
    );
    final data = await LegadoSourceBackupService.buildBackupData(
      {legadoPackIdForName('可用版')},
    );

    final (total, _, _) =
        await LegadoSourceBackupService.restore(data, replace: true);
    expect(total, 2);
    expect(service.sources.length, 2);
    expect(service.byUrl('https://c.com'), isNull);
    expect(LegadoStateStore.exportStates([other.key]), isEmpty);
    expect(LegadoCheckStore.recordFor(other.key), isNull);
  });

  test('不是书源备份文件明确拒绝', () {
    final file = File(path.join(temp.path, 'bad.zip'))
      ..writeAsStringSync('{"kind":"book-backup","sources":[]}');
    expect(
      () => LegadoSourceBackupService.readBackupFile(file),
      throwsA(contains('不是 CMplayer Pro 的书源备份文件')),
    );
  });
}
