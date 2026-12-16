import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/services/site/site_service.dart' show SiteController;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_env.dart';

void main() {
  setUpAll(initTestEnv);

  setUp(resetAllBoxes);

  test('恢复出厂：设置键清空回默认，接口配置/插件/服务保留', () async {
    // 设置类（应被清除）
    await GStorage.setting.put('themeMode', 2);
    await GStorage.setting.put('customColor', 5);
    await GStorage.setting.put('playerKernel', 'mpv');
    await GStorage.setting.put('snifferTimeoutMs', 9999);
    await GStorage.video.put('speedsList', [1.0, 2.0]);
    await GStorage.historyWord.put('searchSiteKeys', ['a']);
    await GStorage.historyWord.put('searchSiteKeys:scope:profile:p1',
        {'selected': <String>[], 'known': ['a']});
    await GStorage.site.put('nodeEngineSites', {'a': 'fp'});
    await GStorage.historyWord.put('searchOnlyDefault', false);
    await GStorage.localCache.put('lastSiteKey', 'xyz');
    // 保留类
    await GStorage.setting.put('siteBackup', {'keep': 1});
    await GStorage.setting.put('customLiveUrl', 'http://live/txt');
    await GStorage.setting.put('danmakuApiList', '[]');
    await GStorage.setting.put('danmakuApiBase', 'http://dm');
    await GStorage.setting.put('parsers', []);
    await GStorage.setting.put('marketList', '[]');
    await GStorage.setting.put('servicesRepo', '[]');
    await GStorage.historyWord.put('searchHistory', ['三体']);

    final removed = await Pref.resetToFactory();

    // 设置键没了，getter 回默认
    expect(GStorage.setting.get('themeMode'), isNull);
    expect(GStorage.setting.get('customColor'), isNull);
    expect(GStorage.setting.get('playerKernel'), isNull);
    expect(Pref.customColor, 16);
    expect(GStorage.video.get('speedsList'), isNull);
    expect(GStorage.historyWord.get('searchSiteKeys'), isNull);
    expect(GStorage.historyWord.get('searchSiteKeys:scope:profile:p1'),
        isNull);
    expect(GStorage.site.get('nodeEngineSites'), isNull);
    expect(GStorage.historyWord.get('searchOnlyDefault'), isNull);
    expect(GStorage.localCache.get('lastSiteKey'), isNull);
    // 搜索历史（数据）保留
    expect(GStorage.historyWord.get('searchHistory'), ['三体']);
    // 接口配置/插件/服务全保留
    expect(GStorage.setting.get('siteBackup'), {'keep': 1});
    expect(GStorage.setting.get('customLiveUrl'), 'http://live/txt');
    expect(GStorage.setting.get('danmakuApiBase'), 'http://dm');
    expect(removed, 4); // themeMode/customColor/playerKernel/snifferTimeoutMs
  });

  test('恢复出厂后弹幕接口配置仍可读（多配置播种链路不断）', () async {
    await GStorage.setting.put('danmakuApiList',
        '[{"name":"本地","url":"http://127.0.0.1:9321/x"}]');
    await GStorage.setting.put('danmakuApiBase', 'http://127.0.0.1:9321/x');
    await Pref.resetToFactory();
    expect(Pref.danmakuApiBase, 'http://127.0.0.1:9321/x');
    expect(Pref.danmakuApiList, hasLength(1));
  });

  // ── 2026-10-20 用户拍板重定义（UI 重置 / 用户资产保留）──
  test('重置保留用户资产键（源配置快照/电视地址）不丢', () async {
    await GStorage.setting.put('siteBackup', {'keep': 1});
    await GStorage.setting.put('customLiveUrl', 'http://live/txt');
    await Pref.resetToFactory();
    expect(GStorage.setting.get('siteBackup'), {'keep': 1});
    expect(GStorage.setting.get('customLiveUrl'), 'http://live/txt');
  });

  test('底部导航开关回默认：首页开，点播/直播/搜索/书架关', () async {
    await GStorage.setting.put('showHomeTab', false);
    await GStorage.setting.put('showVodTab', true);
    await GStorage.setting.put('showLiveTab', true);
    await GStorage.setting.put('showSearchTab', true);
    await GStorage.setting.put('showShelfTab', true);
    await Pref.resetToFactory();
    expect(Pref.showHomeTab, isTrue);
    expect(Pref.showVodTab, isFalse);
    expect(Pref.showLiveTab, isFalse);
    expect(Pref.showSearchTab, isFalse);
    expect(Pref.showShelfTab, isFalse);
  });

  test('自定义 tab：配置保留但全部停用；首页源模式回跟随点播源', () async {
    Pref.customTabs = const [
      CustomTabConfig(id: 'a', label: '小说'),
      CustomTabConfig(id: 'b', label: '音乐', enabled: false),
    ];
    Pref.homeSourceMode = 'custom';
    Pref.homeBrowserUrl = 'https://example.com';
    await Pref.resetToFactory();
    final tabs = Pref.customTabs;
    expect(tabs, hasLength(2), reason: '配置不删');
    expect(tabs.every((c) => !c.enabled), isTrue, reason: '全部停用');
    expect(tabs.first.label, '小说', reason: 'label 等字段原样保留');
    expect(Pref.homeSourceMode, 'follow');
    expect(Pref.homeBrowserUrl, 'https://example.com',
        reason: '用户填的网址属用户配置，保留');
  });

  test('site box：配置保留，当前选择/记忆类 UI 状态清空', () async {
    // 用户资产（保留）
    await GStorage.site.put('profiles', [
      {'id': 'p1', 'name': '接口A', 'url': 'http://cfg'},
    ]);
    await GStorage.site.put('profileSites:p1', [
      {'key': 's1', 'name': '源1'},
    ]);
    await GStorage.site.put('liveProfiles', [
      {'name': '直播A', 'url': 'http://live'},
    ]);
    await GStorage.site.put('lives', [{'name': '接口直播', 'url': 'http://l'}]);
    await GStorage.site.put('livesOverrides', {'u': {'ua': 'X'}});
    await GStorage.site.put('profileParses:p1', [{'name': 'jx'}]);
    // UI 状态（应清）
    await GStorage.site.put('activeProfileId', 'p1');
    await GStorage.site.put('homeSiteKey', 's1');
    await GStorage.site.put('defaultLiveUrl', 'http://live');
    await GStorage.site.put('disabledSiteKeys', ['s1']);
    await GStorage.site.put('webFullscreenDefaultKeys', ['s1']);
    await GStorage.site.put('lastSiteKey:tab:a', 's1');

    await Pref.resetToFactory();

    // 配置在
    expect(GStorage.site.get('profiles'), isNotNull);
    expect(GStorage.site.get('profileSites:p1'), isNotNull);
    expect(GStorage.site.get('liveProfiles'), isNotNull);
    expect(GStorage.site.get('lives'), isNotNull);
    expect(GStorage.site.get('livesOverrides'), isNotNull);
    expect(GStorage.site.get('profileParses:p1'), isNotNull);
    // UI 状态清
    expect(GStorage.site.get('homeSiteKey'), isNull);
    expect(GStorage.site.get('defaultLiveUrl'), isNull);
    expect(GStorage.site.get('disabledSiteKeys'), isNull);
    expect(GStorage.site.get('webFullscreenDefaultKeys'), isNull);
    expect(GStorage.site.get('lastSiteKey:tab:a'), isNull);
    // 「不使用接口」= 合法的 none id（不是空串——空串会在启动回落首个配置）
    expect(GStorage.site.get('activeProfileId'), '__none__');
  });

  test('「不使用接口」哨兵值与 SiteController.noneProfileId 一致', () {
    // storage_pref 不 import SiteController（底层工具避免反向依赖），
    // 故用跨实现锚点锁住两边字面值一致
    expect(SiteController.noneProfileId, '__none__');
  });
}
