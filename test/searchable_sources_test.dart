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

      searchController
        ..setOnlyDefault(true)
        ..setSiteSelected(sites[1], true);
      expect(searchController.onlyDefault.value, isFalse);
      expect(GStorage.getSearchOnlyDefault(), isFalse);

      searchController
        ..setOnlyDefault(true)
        ..deselectAllSites();
      expect(searchController.onlyDefault.value, isFalse);
      expect(GStorage.getSearchOnlyDefault(), isFalse);
    });

    test('仅打开面板同步勾选不关只搜默认源', () {
      SiteController.to.sites.assignAll(twoSites());
      searchController
        ..setOnlyDefault(true)
        ..syncSelectionForSheet();

      expect(searchController.onlyDefault.value, isTrue);
      expect(GStorage.getSearchOnlyDefault(), isTrue);
    });
  });
  // 审计修复：勾选按接口分键、全不选不反转、新增源默认勾选、
  // 只搜默认源过可搜索/禁用过滤。
  group('搜索勾选作用域与全不选', () {
    List<T4Site> twoSites() => [
          T4Site(key: 's1', name: '源一', api: 'https://x/1', sourceType: 't4'),
          T4Site(key: 's2', name: '源二', api: 'https://x/2', sourceType: 't4'),
        ];

    void useProfile(String id) {
      SiteController.to.profiles.assignAll([
        SourceProfile(id: 'p1', name: '接口一'),
        SourceProfile(id: 'p2', name: '接口二'),
      ]);
      SiteController.to.activeProfileId.value = id;
      SiteController.to.activeFolder.value = '';
    }

    test('亲手全不选后同步仍为空，不反转全选', () {
      useProfile('p1');
      SiteController.to.sites.assignAll(twoSites());
      searchController.deselectAllSites();
      expect(searchController.selectedKeys, isEmpty);
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, isEmpty);
    });

    test('勾选按接口分开，切接口互不串选不覆盖', () {
      useProfile('p1');
      SiteController.to.sites.assignAll(twoSites());
      searchController.deselectAllSites();
      expect(searchController.selectedKeys, isEmpty);

      useProfile('p2');
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, ['s1', 's2']);
      searchController.setSiteSelected(twoSites()[0], false);
      expect(searchController.selectedKeys, ['s2']);

      useProfile('p1');
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, isEmpty);

      useProfile('p2');
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, ['s2']);
    });

    test('新增源默认勾选，已取消的旧源不复活', () {
      useProfile('p1');
      final sites = twoSites();
      SiteController.to.sites.assignAll(sites);
      searchController.setSiteSelected(sites[0], false);
      expect(searchController.selectedKeys, ['s2']);

      SiteController.to.sites.assignAll([
        ...sites,
        T4Site(key: 's3', name: '新源', api: 'https://x/3', sourceType: 't4'),
      ]);
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, ['s2', 's3']);
    });

    test('只搜默认源：当前源不可搜/被禁用时不硬搜', () {
      useProfile('p1');
      final sites = [
        T4Site(
            key: 's1',
            name: '不可搜',
            api: 'https://x/1',
            searchable: 0,
            sourceType: 't4'),
        T4Site(key: 's2', name: '源二', api: 'https://x/2', sourceType: 't4'),
      ];
      SiteController.to.sites.assignAll(sites);
      SiteController.to.current.value = sites[0];
      // search() 内部 _effectiveSites 为私有：以状态未变验证未发出
      // 搜索（sites 状态表保持空、关键词不落）
      searchController
        ..setOnlyDefault(true)
        ..search('三体');
      expect(searchController.states, isEmpty);
      expect(searchController.keyword.value, isEmpty);

      SiteController.to.current.value = sites[1];
      SiteController.to.disabledKeys.add('s2');
      searchController.search('三体');
      expect(searchController.states, isEmpty);
      expect(searchController.keyword.value, isEmpty);
    });

    // 审计中等项：被禁用源的勾选曾被一次编辑永久抹掉，
    // 重新启用后不再勾选。休眠保留后应恢复。
    test('禁用源勾选休眠保留，编辑落盘不抹掉、启用后恢复', () {
      useProfile('p1');
      final sites = twoSites();
      SiteController.to.sites.assignAll(sites);
      searchController.selectAllSites();
      expect(searchController.selectedKeys, ['s1', 's2']);

      SiteController.to.disabledKeys.add('s2');
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, ['s1']);
      // 禁用期间亲手编辑另一源并落盘
      searchController.setSiteSelected(sites[0], false);
      searchController.setSiteSelected(sites[0], true);

      SiteController.to.disabledKeys.remove('s2');
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, ['s1', 's2']);
    });

    test('消失源勾选休眠保留，回来恢复；全不选清休眠', () {
      useProfile('p1');
      final sites = twoSites();
      SiteController.to.sites.assignAll(sites);
      searchController.selectAllSites();

      SiteController.to.sites.assignAll([sites[0]]);
      searchController.syncSelectionForSheet();
      searchController.setSiteSelected(sites[0], true);

      SiteController.to.sites.assignAll(sites);
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, ['s1', 's2']);

      SiteController.to.sites.assignAll([sites[0]]);
      searchController.syncSelectionForSheet();
      searchController.deselectAllSites();
      SiteController.to.sites.assignAll(sites);
      searchController.syncSelectionForSheet();
      expect(searchController.selectedKeys, isEmpty);
    });

    // 审计小项：legacy 勾选迁移不得在源集为空/无交集时被吞
    test('legacy 勾选：源集为空或无交集时不消费，有交集才迁入', () async {
      useProfile('p1');
      await GStorage.historyWord.put('searchSiteKeys', ['s2']);
      SiteController.to.sites.assignAll(const []);
      searchController.syncSelectionForSheet();
      expect(GStorage.getLegacySearchSiteKeys(), ['s2']);

      SiteController.to.sites.assignAll([
        T4Site(key: 'other', name: '别源', api: 'https://x/o', sourceType: 't4'),
      ]);
      searchController.syncSelectionForSheet();
      expect(GStorage.getLegacySearchSiteKeys(), ['s2']);

      SiteController.to.sites.assignAll(twoSites());
      searchController.syncSelectionForSheet();
      expect(GStorage.getLegacySearchSiteKeys(), isNull);
      expect(searchController.selectedKeys, ['s2']);
    });
  });
}
