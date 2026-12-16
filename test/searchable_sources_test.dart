// 聚合搜索「可搜索源」入口过滤回归：
// py-local 的 api 恒为空串（py 源走插件 Binder 通道按 site.key 寻址，
// 不消费 api 地址），曾被 `canSearch && api.isNotEmpty` 挡出指定搜索源面板。
// 语义定稿：api 空否只约束 http 源（T4Site.usesHttpApi），引擎类源豁免。
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/pages/search/search_controller.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'helpers/test_env.dart';

void main() {
  late SearchController searchController;

  setUpAll(() {
    Get.testMode = true;
    return initTestEnv();
  });

  setUp(() async {
    await resetAllBoxes();
    Get.put(SiteController()..onInit());
    searchController = Get.put(SearchController());
  });

  tearDown(Get.reset);

  test('usesHttpApi 真值表：引擎类源豁免，http 源要求 api', () {
    expect(T4Site(key: 'a', name: 'a', api: '', sourceType: 'py-local').usesHttpApi,
        isFalse);
    expect(T4Site(key: 'a', name: 'a', api: 'u', sourceType: 'py-online').usesHttpApi,
        isFalse);
    expect(T4Site(key: 'a', name: 'a', api: 'f', sourceType: 'qjs-local').usesHttpApi,
        isFalse);
    expect(
        T4Site(key: 'a', name: 'a', api: 'f', sourceType: 'drpy3-local').usesHttpApi,
        isFalse);
    expect(T4Site(key: 'a', name: 'a', api: 'u', sourceType: 'cms1').usesHttpApi,
        isFalse);
    expect(T4Site(key: 'a', name: 'a', api: 'u').usesHttpApi, isTrue); // 默认 t4
  });

  test('py-local（api 空串）声明 searchable:1 进聚合搜索列表', () {
    SiteController.to.sites.assignAll([
      T4Site(key: 'py_l_x', name: '本地py', api: '', searchable: 1, sourceType: 'py-local'),
    ]);
    expect(searchController.searchable.map((s) => s.key), ['py_l_x']);
  });

  test('http 源防呆保留：api 空仍拦、canSearch=0 仍拦', () {
    SiteController.to.sites.assignAll([
      T4Site(key: 't4_noapi', name: '空api', api: '', sourceType: 't4'),
      T4Site(key: 'py_nosearch', name: '不可搜py', api: '', searchable: 0,
          sourceType: 'py-local'),
      T4Site(key: 't4_ok', name: '正常源', api: 'https://x/api', sourceType: 't4'),
    ]);
    expect(searchController.searchable.map((s) => s.key), ['t4_ok']);
  });

  // 只搜默认源默认开（未设置 = true）曾无视面板全选、只搜当前源
  // 1 个（xu 2026-12-16 录屏搜「疾风劲草」0 结果）：亲手改勾选
  // 必须自动关掉它并持久化，底部开关本身仍可手动打开。
  group('指定搜索源勾选自动关只搜默认源', () {
    List<T4Site> twoSites() => [
          T4Site(key: 's1', name: '源一', api: 'https://x/1', sourceType: 't4'),
          T4Site(key: 's2', name: '源二', api: 'https://x/2', sourceType: 't4'),
        ];

    test('未设置时默认开；点全选后关掉并持久化、勾选为全部', () {
      SiteController.to.sites.assignAll(twoSites());
      expect(searchController.onlyDefault.value, isTrue);
      expect(GStorage.getSearchOnlyDefault(), isTrue);

      searchController.selectAllSites();

      expect(searchController.onlyDefault.value, isFalse);
      expect(GStorage.getSearchOnlyDefault(), isFalse);
      expect(searchController.selectedKeys, ['s1', 's2']);
    });

    test('勾选/取消任一源、全不选都自动关；开关可手动重新打开', () {
      final sites = twoSites();
      SiteController.to.sites.assignAll(sites);

      searchController.setOnlyDefault(true);
      expect(GStorage.getSearchOnlyDefault(), isTrue);
      searchController.setSiteSelected(sites[1], false);
      expect(searchController.onlyDefault.value, isFalse);
      expect(GStorage.getSearchOnlyDefault(), isFalse);

      searchController.setOnlyDefault(true);
      searchController.setSiteSelected(sites[1], true);
      expect(searchController.onlyDefault.value, isFalse);
      expect(GStorage.getSearchOnlyDefault(), isFalse);

      searchController.setOnlyDefault(true);
      searchController.deselectAllSites();
      expect(searchController.onlyDefault.value, isFalse);
      expect(GStorage.getSearchOnlyDefault(), isFalse);
    });

    test('仅打开面板同步勾选不关只搜默认源', () {
      SiteController.to.sites.assignAll(twoSites());
      searchController.setOnlyDefault(true);

      searchController.syncSelectionForSheet();

      expect(searchController.onlyDefault.value, isTrue);
      expect(GStorage.getSearchOnlyDefault(), isTrue);
    });
  });
}
