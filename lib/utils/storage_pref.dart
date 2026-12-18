import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Platform;

import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/site_backup.dart' show SiteBackup;
import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/models/common/filter_display.dart';
import 'package:ds_player/models/common/ui_form.dart';
import 'package:ds_player/plugin/mpv_kernel/models/audio_output_type.dart';
import 'package:ds_player/plugin/mpv_kernel/models/fullscreen_mode.dart';
import 'package:ds_player/plugin/mpv_kernel/models/hwdec_type.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/plugin/mpv_kernel/models/play_repeat.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/models/common/super_resolution_type.dart';
import 'package:ds_player/utils/device_utils.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:flex_seed_scheme/flex_seed_scheme.dart'
    show FlexSchemeVariant;
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:hive_ce/hive.dart' show Box;
import 'package:material_ui/material_ui.dart' show Color, FontWeight, ThemeMode;
import 'package:ds_player/models/danmaku/danmaku_color_mode.dart'
    show DanmakuColorMode;

abstract final class Pref {
  static Box<dynamic> get _setting => GStorage.setting;
  static Box<dynamic> get _video => GStorage.video;

  // ===== 外观 =====
  static ThemeMode get themeMode =>
      ThemeMode.values[_setting.get(SettingBoxKey.themeMode) ?? 1]; // 默认亮色

  static bool get dynamicColor =>
      _setting.get(SettingBoxKey.dynamicColor, defaultValue: false);

  static FlexSchemeVariant get schemeVariant =>
      FlexSchemeVariant.values[_setting.get(
        SettingBoxKey.schemeVariant,
        defaultValue: 0,
      )];

  /// 主题色索引（colorThemeTypes 下标）。
  /// 默认 = 16「落日焰火」——2026-09-21 用户拍板：原默认 19「森野晨绿」
  /// 观感偏冷且渐变对比弱，落日焰火（#FF512F→#F09819 暖橙红渐变）更有
  /// 「放映手册」的影院温度。**改默认值不影响已设置过的用户**（Hive 已存
  /// 键值时以存值为准），仅对全新安装生效。
  static int get customColor =>
      _setting.get(SettingBoxKey.customColor, defaultValue: 16);

  /// 遥控焦点框色（-1 = 跟随主题色；否则 colorThemeTypes 调色板索引）。
  /// TV 焦点视觉统一通道：DsFocusable 描边/光晕/底衬与主题层按钮
  /// focusOverlay/focusSide 全走 AppColors.focusRing（2026-09-26 用户拍板）
  static int get tvFocusColor =>
      _setting.get(SettingBoxKey.tvFocusColor, defaultValue: -1);

  static set tvFocusColor(int v) =>
      _setting.put(SettingBoxKey.tvFocusColor, v);

  static bool get isPureBlackTheme =>
      _setting.get(SettingBoxKey.isPureBlackTheme, defaultValue: false);

  static double get uiScale =>
      _setting.get(SettingBoxKey.uiScale, defaultValue: 1.0);

  static double get defaultTextScale =>
      _setting.get(SettingBoxKey.defaultTextScale, defaultValue: 1.0);

  static FontWeight get appFontWeight {
    final int? val = _setting.get(SettingBoxKey.appFontWeightV2);
    if (val == null) {
      return FontWeight.normal;
    }
    return FontWeight.values[val];
  }

  static Color? get reduceLuxColor {
    final int? color = _setting.get(SettingBoxKey.reduceLuxColor);
    if (color != null && color != 0xFFFFFFFF) {
      return Color(color);
    }
    return null;
  }

  static String get pageTransition => _setting.get(
    SettingBoxKey.pageTransition,
    defaultValue: 'fade',
  );

  /// 界面模式（auto/portrait/landscape，默认 auto 跟随设备）。
  /// 实际生效方向与布局由 resolve(isTv:) 展开（fullmode→fullscreen.dart
  /// applyUiFormOrientation；宽屏布局→utils/wide_layout.dart）。
  static UiForm get uiForm =>
      UiForm.values.elementAtOrNull(
        _setting.get(SettingBoxKey.uiForm, defaultValue: 0),
      ) ??
      UiForm.auto;

  static set uiForm(UiForm v) => _setting.put(SettingBoxKey.uiForm, v.index);

  /// 筛选区显示方式（默认 sheet 弹层=现状；inline=常驻筛选行，
  /// docs/ui/VOD-FILTER-MODE2-DESIGN.md）。仅非左栏形态（竖屏/窄窗）
  /// 生效——宽屏/TV/横屏恒为左侧常驻栏。
  /// setter 双写响应式镜像（filterDisplayNotifier）：常驻缓存页订阅
  /// notifier 重建，直读 Pref 不触发（真机实锤，见 CLAUDE.md）
  static FilterDisplay get filterDisplay =>
      FilterDisplay.values.elementAtOrNull(
        _setting.get(SettingBoxKey.filterDisplay, defaultValue: 0),
      ) ??
      FilterDisplay.sheet;

  static set filterDisplay(FilterDisplay v) {
    _setting.put(SettingBoxKey.filterDisplay, v.index);
    filterDisplayNotifier.value = v;
  }

  /// 常驻筛选行整块折叠态（false=展开默认；true=收起为细条）。
  /// setter 双写 filterCollapsedNotifier（同 filterDisplay 机制）
  static bool get filterCollapsed =>
      _setting.get(SettingBoxKey.filterCollapsed, defaultValue: false);

  static set filterCollapsed(bool v) {
    _setting.put(SettingBoxKey.filterCollapsed, v);
    filterCollapsedNotifier.value = v;
  }

  /// TV 键盘语义强制开关（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.2）：
  /// tv34 等 isTv=false 的环境用它强制「抑制 IME + OK 跳键盘」验收键盘
  /// 链路；真盒子（isTv=true）恒生效不受此开关影响
  static bool get debugTvKb =>
      _setting.get(SettingBoxKey.debugTvKb, defaultValue: false);

  static set debugTvKb(bool v) =>
      _setting.put(SettingBoxKey.debugTvKb, v);

  /// 书架常驻开关（默认关，2026-10-20 用户拍板：新装默认底栏只显示
  /// 首页/AI/实验室/我的 四项）：竖屏底栏与横屏 Rail 的书架入口均随
  /// 开关显隐（同 showHomeTab/showSearchTab 语义）
  static bool get showShelfTab =>
      _setting.get(SettingBoxKey.showShelfTab, defaultValue: false);

  static set showShelfTab(bool v) =>
      _setting.put(SettingBoxKey.showShelfTab, v);

  // ===== 源检测页参数记忆（SOURCE-CHECK-DESIGN §4.2-2）=====

  static String get siteCheckScope => _setting.get(
        SettingBoxKey.siteCheckScope,
        defaultValue: 'all',
      );
  static set siteCheckScope(String v) =>
      _setting.put(SettingBoxKey.siteCheckScope, v);

  static String get siteCheckMode => _setting.get(
        SettingBoxKey.siteCheckMode,
        defaultValue: 'full',
      );
  static set siteCheckMode(String v) =>
      _setting.put(SettingBoxKey.siteCheckMode, v);

  static int get siteCheckConcurrency =>
      _setting.get(SettingBoxKey.siteCheckConcurrency, defaultValue: 16);
  static set siteCheckConcurrency(int v) =>
      _setting.put(SettingBoxKey.siteCheckConcurrency, v);

  static int get siteCheckTimeout =>
      _setting.get(SettingBoxKey.siteCheckTimeout, defaultValue: 10);
  static set siteCheckTimeout(int v) =>
      _setting.put(SettingBoxKey.siteCheckTimeout, v);

  static String get siteCheckKeyword => _setting.get(
        SettingBoxKey.siteCheckKeyword,
        defaultValue: '爱',
      );
  static set siteCheckKeyword(String v) =>
      _setting.put(SettingBoxKey.siteCheckKeyword, v);

  static bool get siteCheckPlayCheck =>
      _setting.get(SettingBoxKey.siteCheckPlayCheck, defaultValue: false);
  static set siteCheckPlayCheck(bool v) =>
      _setting.put(SettingBoxKey.siteCheckPlayCheck, v);

  /// 搜索热搜布局（list/grid/tag，搜索页头部按钮循环切换）
  static String getHotSearchLayout() => _setting.get(
    SettingBoxKey.hotSearchLayout,
    defaultValue: 'list',
  );

  static void setHotSearchLayout(String v) =>
      _setting.put(SettingBoxKey.hotSearchLayout, v);

  /// 文件浏览器源站点 key 集（跨会话识别记忆，读写走 FileBrowserSites）
  static List<String> get fileBrowserSites {
    final raw = _setting.get(SettingBoxKey.fileBrowserSites);
    return raw is List ? raw.cast<String>().toList() : const <String>[];
  }

  static void setFileBrowserSites(List<String> v) =>
      _setting.put(SettingBoxKey.fileBrowserSites, v);

  /// 搜索结果布局（七档 VodCardLayout.name，默认网格；独立于点播全局/热搜）
  static String get searchResultLayout =>
      _setting.get(SettingBoxKey.searchResultLayout, defaultValue: 'grid');

  static void setSearchResultLayout(String v) =>
      _setting.put(SettingBoxKey.searchResultLayout, v);

  /// 点播卡片布局：grid=海报网格（默认）/ list=图文列表 / text=无图文本
  static String get vodCardLayout =>
      _setting.get(SettingBoxKey.vodCardLayout, defaultValue: 'grid');

  static void setVodCardLayout(String v) =>
      _setting.put(SettingBoxKey.vodCardLayout, v);

  /// 历史/收藏页布局（独立于点播全局，docs/ui/HISTORY-FAV-LAYOUT-DESIGN.md）
  static String get historyCardLayout =>
      _setting.get(SettingBoxKey.historyCardLayout, defaultValue: 'grid');

  static void setHistoryCardLayout(String v) =>
      _setting.put(SettingBoxKey.historyCardLayout, v);

  static String get favCardLayout =>
      _setting.get(SettingBoxKey.favCardLayout, defaultValue: 'grid');

  static void setFavCardLayout(String v) =>
      _setting.put(SettingBoxKey.favCardLayout, v);

  /// 书架布局（与点播/收藏同款 7 种，独立记忆）
  static String get shelfCardLayout =>
      _setting.get(SettingBoxKey.shelfCardLayout, defaultValue: 'grid');

  static void setShelfCardLayout(String v) =>
      _setting.put(SettingBoxKey.shelfCardLayout, v);

  /// 本地书自选导入文件夹物理路径（'' = 未选），书架页消费
  static String get bookImportFolder =>
      _setting.get(SettingBoxKey.bookImportFolder, defaultValue: '');

  static void setBookImportFolder(String v) =>
      _setting.put(SettingBoxKey.bookImportFolder, v);

  /// 书架排列：shelf 网格一排三本（默认，xu 2026-12-15）/ list 列表。
  /// 手动切换过会落盘，保留用户选择；没切过的走默认网格。
  static String get shelfLayoutMode =>
      _setting.get(SettingBoxKey.shelfLayoutMode, defaultValue: 'shelf');

  static void setShelfLayoutMode(String v) =>
      _setting.put(SettingBoxKey.shelfLayoutMode, v);

  /// 书籍主题色调 id（follow 跟随应用默认，其余见 BookTheme）
  static String get bookTheme =>
      _setting.get(SettingBoxKey.bookTheme, defaultValue: 'follow');

  static void setBookTheme(String v) =>
      _setting.put(SettingBoxKey.bookTheme, v);

  /// 书籍下载目录（'' = 默认应用目录，下载管理页改）
  static String get bookDownloadDir =>
      _setting.get(SettingBoxKey.bookDownloadDir, defaultValue: '');

  static void setBookDownloadDir(String v) =>
      _setting.put(SettingBoxKey.bookDownloadDir, v);

  static String get readerFontFolder =>
      _setting.get(SettingBoxKey.readerFontFolder, defaultValue: '');

  static void setReaderFontFolder(String v) =>
      _setting.put(SettingBoxKey.readerFontFolder, v);

  // ===== 搜索记录（Pro 0.0.30，xu：搜书没有搜索记录）=====
  // JSON 数组落盘，最近在前，去重，上限 20 条。
  static List<String> _searchHistory(String key) {
    final raw = _setting.get(key, defaultValue: '');
    if (raw is! String || raw.isEmpty) return const [];
    final list = JsonUtils.parseList(raw);
    if (list == null) return const [];
    return [for (final e in list) if (e is String && e.isNotEmpty) e];
  }

  static List<String> _addSearchHistory(String key, String kw) {
    final word = kw.trim();
    if (word.isEmpty) return _searchHistory(key);
    final list = [word, ..._searchHistory(key).where((e) => e != word)];
    final capped = list.take(20).toList();
    _setting.put(key, JsonUtils.encode(capped));
    return capped;
  }

  static List<String> get bookSearchHistory =>
      _searchHistory(SettingBoxKey.bookSearchHistory);

  static List<String> addBookSearchHistory(String kw) =>
      _addSearchHistory(SettingBoxKey.bookSearchHistory, kw);

  static void clearBookSearchHistory() =>
      _setting.put(SettingBoxKey.bookSearchHistory, '');

  static void removeBookSearchHistory(String kw) => _setting.put(
      SettingBoxKey.bookSearchHistory,
      JsonUtils.encode(
          bookSearchHistory.where((e) => e != kw).toList()));

  static List<String> get musicSearchHistory =>
      _searchHistory(SettingBoxKey.musicSearchHistory);

  static List<String> addMusicSearchHistory(String kw) =>
      _addSearchHistory(SettingBoxKey.musicSearchHistory, kw);

  static void clearMusicSearchHistory() =>
      _setting.put(SettingBoxKey.musicSearchHistory, '');

  static void removeMusicSearchHistory(String kw) => _setting.put(
      SettingBoxKey.musicSearchHistory,
      JsonUtils.encode(
          musicSearchHistory.where((e) => e != kw).toList()));

  /// 选集面板每行列数（1=单列列表形态，默认 4）
  static int get episodeColumns =>
      _setting.get(SettingBoxKey.episodeColumns, defaultValue: 4);

  static void setEpisodeColumns(int v) =>
      _setting.put(SettingBoxKey.episodeColumns, v.clamp(1, 6));

  /// 选集按钮高度（逻辑像素，详情面板与播放器弹层共用；默认 32）
  static double get episodeTileHeight =>
      (_setting.get(SettingBoxKey.episodeTileHeight, defaultValue: 32.0)
              as num)
          .toDouble();

  static void setEpisodeTileHeight(double v) => _setting.put(
      SettingBoxKey.episodeTileHeight, v.clamp(28.0, 72.0));

  /// 剧名跑马灯滚动（片名溢出时循环滚动），默认关=静态截断
  static bool get vodNameMarquee =>
      _setting.get(SettingBoxKey.vodNameMarquee, defaultValue: false);

  static void setVodNameMarquee(bool v) =>
      _setting.put(SettingBoxKey.vodNameMarquee, v);

  // ===== 免责声明（docs/ui/DISCLAIMER-DESIGN.md）=====
  /// 已确认的条款版本（0=未确认）
  static int get disclaimerAckVersion =>
      _setting.get(SettingBoxKey.disclaimerAckVersion, defaultValue: 0);

  static void setDisclaimerAckVersion(int v) =>
      _setting.put(SettingBoxKey.disclaimerAckVersion, v);

  // ===== 匿名使用统计（DISCLAIMER.md §9.1 披露，services/media/traffic_stat.dart）=====
  /// 最近一次上报时间戳（毫秒；0=从未上报；距上次不足 10 小时不再上报）
  static int get statLastReportMs =>
      _setting.get(SettingBoxKey.statLastReportMs, defaultValue: 0);

  static void setStatLastReportMs(int v) =>
      _setting.put(SettingBoxKey.statLastReportMs, v);

  /// 第三方统计服务下发的访客 cookie 值（HMACCOUNT；UV 去重凭据）
  static String get statVisitCookie =>
      _setting.get(SettingBoxKey.statVisitCookie, defaultValue: '');

  static void setStatVisitCookie(String v) =>
      _setting.put(SettingBoxKey.statVisitCookie, v);

  // ===== 换源弹层记忆 =====
  /// 布局：list=列表 / grid=3列网格 / compact=4列紧凑 / icons=5列纯图标。
  /// 从未写过新键时迁移旧布尔 sitePickerGrid（true=grid）
  static String get sitePickerLayout {
    final v = _setting.get(SettingBoxKey.sitePickerLayout);
    if (v is String &&
        const ['list', 'grid', 'compact', 'icons'].contains(v)) {
      return v;
    }
    return _setting.get(SettingBoxKey.sitePickerGrid, defaultValue: false)
        ? 'grid'
        : 'list';
  }

  static void setSitePickerLayout(String v) =>
      _setting.put(SettingBoxKey.sitePickerLayout, v);

  /// 上次选中的 tag（''=全部；含固定家族 tag 与动态 [xx] tag）
  static String get sitePickerTag =>
      _setting.get(SettingBoxKey.sitePickerTag, defaultValue: '');

  static void setSitePickerTag(String v) =>
      _setting.put(SettingBoxKey.sitePickerTag, v);

  /// 上次搜索词（已 trim）
  static String get sitePickerKeyword =>
      _setting.get(SettingBoxKey.sitePickerKeyword, defaultValue: '');

  static void setSitePickerKeyword(String v) =>
      _setting.put(SettingBoxKey.sitePickerKeyword, v);

  /// WebView Basic Auth 凭证表（host → {user,pass}），401 时录入按 host 复用
  static Map<String, Map<String, String>> get webviewAuthMap {
    final raw = _setting.get(SettingBoxKey.webviewAuthMap);
    if (raw is Map) {
      return raw.map((k, v) => MapEntry(
            k.toString(),
            v is Map
                ? Map<String, String>.from(v.map(
                    (kk, vv) => MapEntry(kk.toString(), vv.toString())))
                : const <String, String>{},
          ));
    }
    return {};
  }

  static void setWebviewAuth(String host, String user, String pass) {
    final m = webviewAuthMap;
    m[host] = {'user': user, 'pass': pass};
    _setting.put(SettingBoxKey.webviewAuthMap, m);
  }

  static (String, String)? getWebviewAuth(String host) {
    final e = webviewAuthMap[host];
    if (e == null) return null;
    return (e['user'] ?? '', e['pass'] ?? '');
  }

  // ===== 背景图（外观设置） =====
  /// none / builtin / image / custom
  ///
  /// 默认 `image`（2026-09-21 用户拍板：新装即带壁纸，与默认主题
  /// 「落日焰火」配套；原默认 none 的首屏观感偏空）。其余背景参数
  /// （opacity 1.0 / glass true / blur 0 / dim 0）的默认值本就与
  /// 外观页推荐配置一致，无需另改。
  static String get bgType =>
      _setting.get(SettingBoxKey.bgType, defaultValue: 'image');

  static void setBgType(String v) => _setting.put(SettingBoxKey.bgType, v);

  static int get bgBuiltinIndex =>
      _setting.get(SettingBoxKey.bgBuiltinIndex, defaultValue: 0);

  static void setBgBuiltinIndex(int v) =>
      _setting.put(SettingBoxKey.bgBuiltinIndex, v);

  /// 内置图片背景下标（assets/bg 21 张，`01.webp`~`21.webp`）。
  /// 默认 = 4（第 5 张，2026-09-21 用户指定，与默认主题「落日焰火」配套）。
  static int get bgImageIndex =>
      _setting.get(SettingBoxKey.bgImageIndex, defaultValue: 4);

  static void setBgImageIndex(int v) =>
      _setting.put(SettingBoxKey.bgImageIndex, v);

  static String get bgCustomPath =>
      _setting.get(SettingBoxKey.bgCustomPath, defaultValue: '');

  static void setBgCustomPath(String v) =>
      _setting.put(SettingBoxKey.bgCustomPath, v);

  /// 高斯模糊（仅自定义图片有效，默认关：默认看清原图，想要磨砂再开）
  static bool get bgBlur =>
      _setting.get(SettingBoxKey.bgBlur, defaultValue: false);

  static void setBgBlur(bool v) => _setting.put(SettingBoxKey.bgBlur, v);

  /// 蒙层浓度 0~0.7（亮色白幕/暗色黑幕，保证前景可读性）
  static double get bgDim =>
      _setting.get(SettingBoxKey.bgDim, defaultValue: 0.30);

  static void setBgDim(double v) => _setting.put(SettingBoxKey.bgDim, v);

  /// 玻璃质感：顶栏/底部导航/卡片半透明毛玻璃（关 = 只透出背景不加玻璃）
  static bool get bgGlass =>
      _setting.get(SettingBoxKey.bgGlass, defaultValue: true);

  static void setBgGlass(bool v) => _setting.put(SettingBoxKey.bgGlass, v);

  /// 背景图层透明度 0–1（默认 1 = 不透明）
  static double get bgOpacity =>
      _setting.get(SettingBoxKey.bgOpacity, defaultValue: 1.0);

  static void setBgOpacity(double v) =>
      _setting.put(SettingBoxKey.bgOpacity, v.clamp(0.0, 1.0));

  /// 背景图高斯模糊强度 σ 0–30（0 = 关）。未写过此键的老用户按旧布尔
  /// bgBlur 迁移（true→10，false/新用户→0），布尔键保留不再消费
  static double get bgBlurSigma {
    final v = _setting.get(SettingBoxKey.bgBlurSigma);
    if (v == null) return bgBlur ? 10.0 : 0.0;
    return (v as num).toDouble().clamp(0.0, 30.0);
  }

  static void setBgBlurSigma(double v) =>
      _setting.put(SettingBoxKey.bgBlurSigma, v.clamp(0.0, 30.0));

  /// 玻璃面板不透明度基准 0.3–0.85（默认 0.6；夜场乘 0.92 系数深一档）
  static double get bgGlassOpacity =>
      _setting.get(SettingBoxKey.bgGlassOpacity, defaultValue: 0.60);

  static void setBgGlassOpacity(double v) =>
      _setting.put(SettingBoxKey.bgGlassOpacity, v.clamp(0.30, 0.85));

  // ===== 加载动画（功能已删除，2026-12-03 下线；以下 accessor 保留——
  // Pref 门面只增不改，API 快照更新脚本 tools/arch3/arch3_check.py
  // 在本仓库不存在，无法同步快照，故不删；调用方已全部移除）=====
  /// off=骨架屏 / builtin=内置（按 loadingAnimBuiltin）/ custom=自定义选中项
  static String get loadingAnimMode =>
      _setting.get(SettingBoxKey.loadingAnimMode, defaultValue: 'builtin');

  static void setLoadingAnimMode(String v) =>
      _setting.put(SettingBoxKey.loadingAnimMode, v);

  /// 内置素材 id（dance/hudie，默认 dance）
  static String get loadingAnimBuiltin =>
      _setting.get(SettingBoxKey.loadingAnimBuiltin, defaultValue: 'dance');

  static void setLoadingAnimBuiltin(String v) =>
      _setting.put(SettingBoxKey.loadingAnimBuiltin, v);

  /// 自定义素材库（文件绝对路径有序表，JSON）。
  /// 必须返回**可变新列表**：调用方（导入 add / 删除 removeAt）直接原地
  /// 改——曾返回 const []（键未写过分支）致首次导入 add 抛
  /// 「Cannot add to an unmodifiable list」（2026-09-30 小米实锤）
  static List<String> get loadingAnimPaths {
    final raw = _setting.get(SettingBoxKey.loadingAnimPaths);
    if (raw is String && raw.isNotEmpty) {
      final list = JsonUtils.parseStrict(raw);
      if (list is List) return list.cast<String>().toList();
    }
    return [];
  }

  static void setLoadingAnimPaths(List<String> v) => _setting.put(
      SettingBoxKey.loadingAnimPaths, v.isEmpty ? '' : jsonEncode(v));

  /// 当前选中项路径（空 = custom 模式回落内置 dance）
  static String get loadingAnimPath =>
      _setting.get(SettingBoxKey.loadingAnimPath, defaultValue: '');

  static void setLoadingAnimPath(String v) =>
      _setting.put(SettingBoxKey.loadingAnimPath, v);

  // ===== 播放器通用 =====

  static bool get enableQuickDouble =>
      _setting.get(SettingBoxKey.enableQuickDouble, defaultValue: true);

  static bool get fullScreenGestureReverse =>
      _setting.get(SettingBoxKey.fullScreenGestureReverse, defaultValue: false);

  static bool get enableSlideVolumeBrightness => _setting.get(
    SettingBoxKey.enableSlideVolumeBrightness,
    defaultValue: true,
  );

  static bool get enableSlideFS =>
      _setting.get(SettingBoxKey.enableSlideFS, defaultValue: true);

  static int get fastForBackwardDuration =>
      _setting.get(SettingBoxKey.fastForBackwardDuration, defaultValue: 10);

  static bool get enableLongShowControl =>
      _setting.get(SettingBoxKey.enableLongShowControl, defaultValue: false);

  static bool get autoEnterFullScreen =>
      _setting.get(SettingBoxKey.autoEnterFullScreen, defaultValue: false);

  static bool get autoExitFullscreen =>
      _setting.get(SettingBoxKey.autoExitFullscreen, defaultValue: true);

  static bool get autoPlayEnable =>
      _setting.get(SettingBoxKey.autoPlayEnable, defaultValue: false);

  static bool get enableVerticalExpand =>
      _setting.get(SettingBoxKey.enableVerticalExpand, defaultValue: false);

  static bool get tempPlayerConf =>
      _setting.get(SettingBoxKey.tempPlayerConf, defaultValue: false);

  static bool get keyboardControl =>
      _setting.get(SettingBoxKey.keyboardControl, defaultValue: true);

  static bool get showFSActionItem =>
      _setting.get(SettingBoxKey.showFSActionItem, defaultValue: true);

  static bool get showFsLockBtn =>
      _setting.get(SettingBoxKey.showFsLockBtn, defaultValue: true);

  static bool get showFsScreenshotBtn =>
      _setting.get(SettingBoxKey.showFsScreenshotBtn, defaultValue: true);

  /// 播放器屏显 OSD（2.1.6）：总开关 + 五个分项，默认全开
  static bool get osdEnabled =>
      _setting.get(SettingBoxKey.osdEnabled, defaultValue: true);

  static set osdEnabled(bool v) =>
      _setting.put(SettingBoxKey.osdEnabled, v);

  static bool get osdShowTitle =>
      _setting.get(SettingBoxKey.osdShowTitle, defaultValue: true);

  static set osdShowTitle(bool v) =>
      _setting.put(SettingBoxKey.osdShowTitle, v);

  static bool get osdShowResolution =>
      _setting.get(SettingBoxKey.osdShowResolution, defaultValue: true);

  static set osdShowResolution(bool v) =>
      _setting.put(SettingBoxKey.osdShowResolution, v);

  static bool get osdShowClock =>
      _setting.get(SettingBoxKey.osdShowClock, defaultValue: true);

  static set osdShowClock(bool v) =>
      _setting.put(SettingBoxKey.osdShowClock, v);

  static bool get osdShowProgress =>
      _setting.get(SettingBoxKey.osdShowProgress, defaultValue: true);

  static set osdShowProgress(bool v) =>
      _setting.put(SettingBoxKey.osdShowProgress, v);

  static bool get osdShowSpeed =>
      _setting.get(SettingBoxKey.osdShowSpeed, defaultValue: true);

  static set osdShowSpeed(bool v) =>
      _setting.put(SettingBoxKey.osdShowSpeed, v);

  static bool get enableShrinkVideoSize =>
      _setting.get(SettingBoxKey.enableShrinkVideoSize, defaultValue: true);

  static bool get darkVideoPage =>
      _setting.get(SettingBoxKey.darkVideoPage, defaultValue: false);

  static bool get showWindowTitleBar =>
      _setting.get(SettingBoxKey.showWindowTitleBar, defaultValue: true);

  static bool get setSystemBrightness =>
      _setting.get(SettingBoxKey.setSystemBrightness, defaultValue: false);

  static bool get feedBackEnable =>
      _setting.get(SettingBoxKey.feedBackEnable, defaultValue: false);

  static double get defaultToastOp =>
      _setting.get(SettingBoxKey.defaultToastOp, defaultValue: 1.0);

  // ===== 全屏模式 =====
  static FullScreenMode get fullScreenMode {
    int? index = _setting.get(SettingBoxKey.fullScreenMode);
    if (index == null) {
      final FullScreenMode mode = horizontalScreen && DeviceUtils.isTablet
          ? FullScreenMode.none
          : FullScreenMode.auto;
      _setting.put(SettingBoxKey.fullScreenMode, mode.index);
      return mode;
    }
    return FullScreenMode.values[index];
  }

  static bool get horizontalScreen {
    bool? horizontalScreen = _setting.get(SettingBoxKey.horizontalScreen);
    if (horizontalScreen == null) {
      final isTablet = DeviceUtils.isTablet;
      _setting.put(SettingBoxKey.horizontalScreen, isTablet);
      return isTablet;
    }
    return horizontalScreen;
  }

  static bool get removeSafeArea =>
      _setting.get(SettingBoxKey.removeSafeArea, defaultValue: false);

  static int get angleDegrees =>
      _setting.get(SettingBoxKey.angleDegrees, defaultValue: 30);

  static bool get horizontalSeasonPanel => _setting.get(
    SettingBoxKey.horizontalSeasonPanel,
    defaultValue: horizontalScreen,
  );

  // ===== 播放内核 =====
  static bool get enableHA =>
      _setting.get(SettingBoxKey.enableHA, defaultValue: true);

  static String get hardwareDecoding => _setting.get(
    SettingBoxKey.hardwareDecoding,
    defaultValue: Platform.isAndroid
        ? HwDecType.androidDefault
        : HwDecType.auto.hwdec,
  );

  static String get videoSync => _setting.get(
    SettingBoxKey.videoSync,
    defaultValue: 'display-resample',
  );

  static String get audioOutput => _setting.get(
    SettingBoxKey.audioOutput,
    defaultValue: AudioOutput.defaultValue,
  );

  static String get autosync => _setting.get(
    SettingBoxKey.autosync,
    defaultValue: Platform.isAndroid ? '30' : '0',
  );

  static String get audioNormalization =>
      _setting.get(SettingBoxKey.audioNormalization, defaultValue: '0');

  static String get fallbackNormalization =>
      _setting.get(SettingBoxKey.fallbackNormalization, defaultValue: '0');

  static SuperResolutionType get superResolutionType {
    SuperResolutionType? type;
    final index = _setting.get(SettingBoxKey.superResolutionType);
    if (index != null) {
      type = SuperResolutionType.values.elementAtOrNull(index);
    }
    return type ?? SuperResolutionType.disable;
  }

  static double get bufferSec =>
      _setting.get(SettingBoxKey.bufferSec, defaultValue: 16.0);

  static double get bufferSize =>
      _setting.get(SettingBoxKey.bufferSize, defaultValue: 4.0);

  static Map<String, String> initBuffer(
      {double playbackSpeed = 1.0, bool fastStart = false}) {
    // 快起步档（2.1.4，WiFi/有线）：首播缓存 4s、预读 0.5s——demuxer 初始
    // 预取目标从 16s 降到 4s（cache-secs 覆盖 readahead 取大者），首帧更快；
    // 保守档（蜂窝/未知，默认）：沿用 bufferSec/bufferSize 旧值（16s/4MB）
    // 与 mpv 默认预读 1s，弱网不降质。
    final bufSec = (fastStart ? 4.0 : Pref.bufferSec) * playbackSpeed;
    final bufSiz = (Pref.bufferSize * 0x100000).toStringAsFixed(0);
    return {
      'cache': 'yes',
      'cache-secs': bufSec.toStringAsFixed(3),
      'demuxer-readahead-secs': (fastStart ? 0.5 : 1.0).toStringAsFixed(3),
      'demuxer-hysteresis-secs': (bufSec / 1.5).toStringAsFixed(3),
      'demuxer-max-bytes': bufSiz,
      'demuxer-max-back-bytes': bufSiz,
    };
  }

  static Map<String, String> initLiveBuffer() {
    return {
      'cache': 'yes',
      'demuxer-max-bytes': (Pref.bufferSize * 0x200000).toStringAsFixed(0),
      'demuxer-max-back-bytes': '0',
    };
  }

  static double get desktopVolume =>
      _setting.get(SettingBoxKey.desktopVolume, defaultValue: 1.0);

  static double get maxVolume =>
      _setting.get(SettingBoxKey.maxVolume, defaultValue: 2.0);

  static bool get preInitPlayer =>
      _setting.get(SettingBoxKey.preInitPlayer, defaultValue: false);

  static bool get enableBackgroundPlay =>
      _setting.get(SettingBoxKey.enableBackgroundPlay, defaultValue: true);

  static bool get enableAutoLongPressSpeed =>
      _setting.get(SettingBoxKey.enableAutoLongPressSpeed, defaultValue: false);

  static bool get enableDragSubtitle =>
      _setting.get(SettingBoxKey.enableDragSubtitle, defaultValue: false);

  static bool get continuePlayInBackground =>
      _setting.get(SettingBoxKey.continuePlayInBackground, defaultValue: false);

  static bool get autoPiP =>
      _setting.get(SettingBoxKey.autoPiP, defaultValue: false);

  /// 播放自定义 UA（空 = 发空 UA 头，不放行播放器默认 UA）
  static String get customUserAgent =>
      _setting.get(SettingBoxKey.customUserAgent, defaultValue: '');

  static void setCustomUserAgent(String v) =>
      _setting.put(SettingBoxKey.customUserAgent, v);

  /// 弹幕接口自动匹配（todo4#11：源未回 danmaku 时按片名走弹幕接口，
  /// 关 = 仅用源自带弹幕）
  static bool get danmakuAutoMatch =>
      _setting.get(SettingBoxKey.danmakuAutoMatch, defaultValue: true);

  static set danmakuAutoMatch(bool v) => _setting.put(SettingBoxKey.danmakuAutoMatch, v);

  /// 自动匹配最小时长（分钟，2026-09-22）：视频时长低于该值（短剧/短内容）
  /// 不发起接口匹配请求；0 = 不限。默认 10 分钟。
  static int get danmakuMinDurationMin =>
      _setting.get(SettingBoxKey.danmakuMinDurationMin, defaultValue: 10);

  static set danmakuMinDurationMin(int v) =>
      _setting.put(SettingBoxKey.danmakuMinDurationMin, v < 0 ? 0 : v);

  /// 详情页续播开关（todo9#3，2026-09-22）：整部播完后自动进入并播放
  /// 来源列表的下一部（列表页点击时登记，详情页快照查相邻项）
  static bool get autoPlayNextVod =>
      _setting.get(SettingBoxKey.autoPlayNextVod, defaultValue: false);

  static set autoPlayNextVod(bool v) => _setting.put(SettingBoxKey.autoPlayNextVod, v);

  /// 新默认弹幕接口（danmu_api，Netlify 部署；裸 host，匹配服务自动补 /danmaku）。
  static const _defaultDanmakuApi = 'https://chipper-belekoy-1ca22a.netlify.app';

  /// 旧默认（2026-12-03 前）：本地弹幕插件地址；插件中心已拿掉，本机没有
  /// 这个服务——已存的旧值只认准这一条，当作没设过。
  static const _legacyLocalDanmakuApi = 'http://127.0.0.1:9321/87654321';

  /// 已存值归一：空或旧本机地址 → 新默认；用户自己填的其他地址原样保留。
  static String _danmakuApiOrDefault(String? v) {
    if (v == null || v.isEmpty || v == _legacyLocalDanmakuApi) {
      return _defaultDanmakuApi;
    }
    return v;
  }

  /// 弹幕接口 base（dandanplay v2 协议兼容）。
  ///
  /// 默认指向**网上的 danmu_api**（Netlify 部署，旧壳 0.1.130 同款，
  /// 2026-12-03 run18）：打开视频自动出弹幕，不用装任何东西。官方
  /// `api.dandanplay.net` 的 v2 端点需客户端签名，裸调不可达（等于没配）。
  /// 用户仍可在设置里改回官方或自建。
  static String get danmakuApiBase {
    final list = danmakuApiList;
    final act = _setting.get(SettingBoxKey.danmakuApiActive, defaultValue: '') as String;
    // 当前启用项优先；active 失效（被删）回落首项；列表空（理论不可达）
    // 回落旧单值键
    for (final e in list) {
      if (e['url'] == act) return e['url']!;
    }
    if (list.isNotEmpty) return list.first['url']!;
    return _danmakuApiOrDefault(
        _setting.get(SettingBoxKey.danmakuApiBase)?.toString());
  }

  static set danmakuApiBase(String v) {
    final url = v.trim();
    if (url.isEmpty) return;
    final list = danmakuApiList;
    final i = list.indexWhere((e) => e['url'] == url);
    if (i >= 0) {
      // 已在列表：直接切换启用
      _setting.put(SettingBoxKey.danmakuApiActive, url);
      return;
    }
    // 修改当前启用项的地址（就地编辑语义，danmaku_base 自动化依赖）；
    // 启用项不在列表（默认态）时改写首项
    final act = _setting.get(SettingBoxKey.danmakuApiActive, defaultValue: '') as String;
    final j = list.indexWhere((e) => e['url'] == act);
    if (j >= 0) {
      list[j] = {'name': list[j]['name'] ?? '', 'url': url};
    } else {
      list.add({'name': '自定义', 'url': url});
    }
    saveDanmakuApis(list, url);
  }

  /// 弹幕接口列表（2026-09-21 需求：像点播接口配置那样多接口随用户切换）。
  /// url 即身份（列表内唯一，等同源配置的 id）；getter 无副作用——空列表
  /// 现算播种（旧 danmakuApiBase 单值用户零感知迁移），UI 落盘走
  /// [saveDanmakuApis]。
  static List<Map<String, String>> get danmakuApiList {
    final raw = _setting.get(SettingBoxKey.danmakuApiList)?.toString();
    if (raw != null && raw.isNotEmpty) {
      try {
        final v = jsonDecode(raw);
        if (v is List && v.isNotEmpty) {
          // 只跳过空地址。用户亲手加的条目一律保留——哪怕是旧本机地址
          // 127.0.0.1:9321（以前直接滤掉，加完列表里看不见，是 bug）；
          // 旧默认的迁移由下面的默认播种经 _danmakuApiOrDefault 处理，
          // 不靠这里过滤；滤完空了就落到默认播种
          final list = <Map<String, String>>[];
          for (final e in v) {
            if (e is! Map) continue;
            final url = '${e['url']}';
            if (url.isEmpty) continue;
            list.add({'name': '${e['name'] ?? ''}', 'url': url});
          }
          if (list.isNotEmpty) return list;
        }
      } catch (_) {}
    }
    return [
      {
        'name': '默认弹幕接口',
        'url': _danmakuApiOrDefault(
            _setting.get(SettingBoxKey.danmakuApiBase)?.toString()),
      }
    ];
  }

  /// 列表与激活项成对落盘（避免两键不同步）；[activeUrl] 必须在列表中。
  static void saveDanmakuApis(
      List<Map<String, String>> list, String activeUrl) {
    _setting
      ..put(SettingBoxKey.danmakuApiList, jsonEncode(list))
      ..put(SettingBoxKey.danmakuApiActive, activeUrl);
  }

  // ===== 弹幕手动匹配记忆（danmu-search）=====
  /// key = `siteKey:vodId|episodeIndex` → 值 = DanmakuCandidate JSON。
  /// 用户手动搜索选中的映射优先于自动匹配，跨会话生效。
  static Map<String, String> get danmakuManualMap {
    final raw = _setting.get(SettingBoxKey.danmakuManualMap)?.toString();
    if (raw == null || raw.isEmpty) return {};
    final v = jsonDecode(raw);
    if (v is! Map) return {};
    return {
      for (final e in v.entries)
        if (e.key is String && e.value != null)
          e.key as String: e.value.toString(),
    };
  }

  static void saveDanmakuManual(String key, String candJson) {
    try {
      final map = danmakuManualMap;
      map[key] = candJson;
      while (map.length > 200) {
        map.remove(map.keys.first); // jsonDecode 保插入序，删最早写入
      }
      _setting.put(SettingBoxKey.danmakuManualMap, jsonEncode(map));
    } catch (_) {}
  }

  static void removeDanmakuManual(String key) {
    try {
      final map = danmakuManualMap;
      if (map.remove(key) != null) {
        _setting.put(SettingBoxKey.danmakuManualMap, jsonEncode(map));
      }
    } catch (_) {}
  }

  /// 底部导航常驻搜索 tab（默认关：搜索入口在点播区右上角）
  static bool get showSearchTab =>
      _setting.get(SettingBoxKey.showSearchTab, defaultValue: false);

  static set showSearchTab(bool v) =>
      _setting.put(SettingBoxKey.showSearchTab, v);

  /// 启动崩溃守卫：上次启动正在加载的首页源 key（2.1.4，MarcoMovie 机制 5）；
  /// null = 上次启动没有未完成的首页加载。
  static String? get bootGuardSiteKey =>
      _setting.get(SettingBoxKey.bootGuardSiteKey)?.toString();

  static set bootGuardSiteKey(String? v) {
    if (v == null || v.isEmpty) {
      _setting.delete(SettingBoxKey.bootGuardSiteKey);
    } else {
      _setting.put(SettingBoxKey.bootGuardSiteKey, v);
    }
  }

  /// 启动崩溃守卫：连续崩溃次数（2.1.4）；干净启动后清零。
  static int get bootGuardCrashes =>
      _setting.get(SettingBoxKey.bootGuardCrashes, defaultValue: 0);

  static set bootGuardCrashes(int v) =>
      _setting.put(SettingBoxKey.bootGuardCrashes, v);

  /// 底部导航常驻首页 tab（默认开）
  static bool get showHomeTab =>
      _setting.get(SettingBoxKey.showHomeTab, defaultValue: true);

  static set showHomeTab(bool v) =>
      _setting.put(SettingBoxKey.showHomeTab, v);

  /// 底部导航常驻点播 tab（默认关，2026-10-20 用户拍板：点播/电视从
  /// 「恒显固定项」降为可关项，新装默认只显示 首页/我的）
  static bool get showVodTab =>
      _setting.get(SettingBoxKey.showVodTab, defaultValue: false);

  static set showVodTab(bool v) => _setting.put(SettingBoxKey.showVodTab, v);

  /// 底部导航常驻电视 tab（默认关，同上）
  static bool get showLiveTab =>
      _setting.get(SettingBoxKey.showLiveTab, defaultValue: false);

  static set showLiveTab(bool v) => _setting.put(SettingBoxKey.showLiveTab, v);

  /// 自定义底部导航标签页配置（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §2.1）
  static List<CustomTabConfig> get customTabs =>
      CustomTabConfig.listFromPref(
          _setting.get(SettingBoxKey.customTabs)?.toString());

  static set customTabs(List<CustomTabConfig> v) => _setting.put(
      SettingBoxKey.customTabs,
      JsonUtils.encode(v.map((e) => e.toJson()).toList()));

  /// 用户导入的源文件夹列表（绝对路径有序表；文件夹导入时持久化，
  /// 本地源同步时除内置目录外一并扫描；文件夹被删/移走时扫描跳过）
  static List<String> get importedSourceFolders {
    final raw = _setting.get(SettingBoxKey.importedSourceFolders);
    if (raw is String && raw.isNotEmpty) {
      final list = JsonUtils.parseStrict(raw);
      if (list is List) return list.cast<String>().toList();
    }
    return [];
  }

  static set importedSourceFolders(List<String> v) => _setting.put(
      SettingBoxKey.importedSourceFolders,
      v.isEmpty ? '' : JsonUtils.encode(v));

  /// 单源接口卡拖动顺序（单源站点 key 有序表；卡内拖动时持久化，
  /// 单源列表按此排，未存序的追加末尾）
  static List<String> get singleSourceOrder {
    final raw = _setting.get(SettingBoxKey.singleSourceOrder);
    if (raw is String && raw.isNotEmpty) {
      final list = JsonUtils.parseStrict(raw);
      if (list is List) return list.cast<String>().toList();
    }
    return [];
  }

  static set singleSourceOrder(List<String> v) => _setting.put(
      SettingBoxKey.singleSourceOrder,
      v.isEmpty ? '' : JsonUtils.encode(v));

  /// 小说/漫画详情页自动全屏阅读（默认开，2026-10-13：书架直点的丝滑
  /// 全屏体验推广到所有详情入口；关闭 = 进详情先看选集手动点章）
  static bool get readerAutoFullscreen =>
      _setting.get(SettingBoxKey.readerAutoFullscreen, defaultValue: true);

  static set readerAutoFullscreen(bool v) =>
      _setting.put(SettingBoxKey.readerAutoFullscreen, v);


  /// 音乐悬浮球（默认开）——旧开关，仅作挂件形态迁移源
  static bool get musicBallEnabled =>
      _setting.get(SettingBoxKey.musicBallEnabled, defaultValue: true);

  static set musicBallEnabled(bool v) =>
      _setting.put(SettingBoxKey.musicBallEnabled, v);

  /// 音乐迷你条（默认开）——旧开关，语义并入球态单击展开，仅作迁移源
  static bool get musicMiniBarEnabled =>
      _setting.get(SettingBoxKey.musicMiniBarEnabled, defaultValue: true);

  static set musicMiniBarEnabled(bool v) =>
      _setting.put(SettingBoxKey.musicMiniBarEnabled, v);

  /// 前台挂件形态（MusicWidgetForm index；null=未写入 → 控制器走旧双开关迁移）
  static int? get musicWidgetForm {
    final v = _setting.get(SettingBoxKey.musicWidgetForm);
    if (v is int && v >= 0) return v;
    return null;
  }

  static set musicWidgetForm(int? v) =>
      _setting.put(SettingBoxKey.musicWidgetForm, v ?? -1);

  /// 音乐循环模式（PlayRepeatMode index，独立于视频播放的 playRepeatMode）
  static int get musicRepeatMode =>
      _setting.get(SettingBoxKey.musicRepeatMode,
          defaultValue: PlayRepeatMode.listLoop.index);

  static set musicRepeatMode(int v) =>
      _setting.put(SettingBoxKey.musicRepeatMode, v);

  /// 音乐随机开关
  static bool get musicShuffle =>
      _setting.get(SettingBoxKey.musicShuffle, defaultValue: false);

  static set musicShuffle(bool v) =>
      _setting.put(SettingBoxKey.musicShuffle, v);

  /// 歌单收藏卡独立播放方式（0顺序/1列表循环/2单曲循环/3随机，
  /// 默认列表循环；与历史卡、全局方式互不影响，xu 2026-12-15）
  static int get musicFavCardMode =>
      _setting.get(SettingBoxKey.musicFavCardMode, defaultValue: 1);

  static set musicFavCardMode(int v) =>
      _setting.put(SettingBoxKey.musicFavCardMode, v);

  /// 歌单历史卡独立播放方式（同上编码）
  static int get musicHistoryCardMode =>
      _setting.get(SettingBoxKey.musicHistoryCardMode, defaultValue: 1);

  static set musicHistoryCardMode(int v) =>
      _setting.put(SettingBoxKey.musicHistoryCardMode, v);

  /// 音乐悬浮球位置（相对比例 [dx, dy]）
  static List<double>? get musicFabPos {
    final v = _setting.get(SettingBoxKey.musicFabPos);
    if (v is List && v.length >= 2) return List<double>.from(v);
    return null;
  }

  static set musicFabPos(List<double>? v) =>
      _setting.put(SettingBoxKey.musicFabPos, v);

  /// 后台灵动岛悬浮窗（岛形胶囊形态退后台在挖孔处保留岛；需悬浮窗授权）
  static bool get musicIslandBg =>
      _setting.get(SettingBoxKey.musicIslandBg, defaultValue: false);

  static set musicIslandBg(bool v) =>
      _setting.put(SettingBoxKey.musicIslandBg, v);

  /// 贴边小圆钮位置（[边 0左/1右/2上/3下, 沿边比例, 15]；
  /// 无格式标记的旧值忽略，null/旧值=默认右边四成高）
  static List<double>? get musicIslandPos {
    final v = _setting.get(SettingBoxKey.musicIslandPos);
    if (v is List && v.length >= 2) return List<double>.from(v);
    return null;
  }

  static set musicIslandPos(List<double>? v) =>
      _setting.put(SettingBoxKey.musicIslandPos, v);

  /// 系统通知权限已主动申请标记（Android 13+，MediaNotif 消费，见其类注释）
  static bool get musicNotifAsked =>
      _setting.get(SettingBoxKey.musicNotifAsked, defaultValue: false);

  static set musicNotifAsked(bool v) =>
      _setting.put(SettingBoxKey.musicNotifAsked, v);

  /// 正在播放快照（0.0.78）：队列 JSON，null=无/已清除
  static String? get musicPlaybackQueue {
    final v = _setting.get(SettingBoxKey.musicPlaybackQueue);
    return v is String && v.isNotEmpty ? v : null;
  }

  static set musicPlaybackQueue(String? v) =>
      _setting.put(SettingBoxKey.musicPlaybackQueue, v);

  /// 正在播放进度 JSON（下标/位置/时长），null=无
  static String? get musicPlaybackProgress {
    final v = _setting.get(SettingBoxKey.musicPlaybackProgress);
    return v is String && v.isNotEmpty ? v : null;
  }

  static set musicPlaybackProgress(String? v) =>
      _setting.put(SettingBoxKey.musicPlaybackProgress, v);

  /// 本地音乐目录（升级篇 §6.1）：'' = 未设置 → LocalMusicService 按平台
  /// 解析默认（不落盘）。下载目录 = 扫描目录，同键双义
  static String get musicLocalDir =>
      _setting.get(SettingBoxKey.musicLocalDir, defaultValue: '');

  static set musicLocalDir(String v) =>
      _setting.put(SettingBoxKey.musicLocalDir, v);

  /// 音乐雷达预设位置开关（升级篇 §9.3）：目录 md5 → bool 的 JSON 串，
  /// 缺项默认全开；空串/解析失败 = 全开
  static Map<String, bool> get musicRadarPresets {
    final raw = _setting.get(SettingBoxKey.musicRadarPresets);
    if (raw is String && raw.isNotEmpty) {
      final json = JsonUtils.parseStrict(raw);
      if (json is Map) {
        return json.map((k, v) => MapEntry(k.toString(), v == true));
      }
    }
    return const {};
  }

  static set musicRadarPresets(Map<String, bool> v) => _setting.put(
      SettingBoxKey.musicRadarPresets,
      v.isEmpty ? '' : jsonEncode(v));

  /// 音乐雷达自定义扫描目录（升级篇 §9.7「管理扫描位置」）：JSON 字符串列表
  static String get radarCustomDirs =>
      _setting.get(SettingBoxKey.musicRadarCustomDirs, defaultValue: '');

  static set radarCustomDirs(String v) =>
      _setting.put(SettingBoxKey.musicRadarCustomDirs, v);

  /// 本地音乐自选文件夹物理路径（'' = 未选），LocalMusicService 消费
  static String get musicPickedFolder =>
      _setting.get(SettingBoxKey.musicPickedFolder, defaultValue: '');

  static set musicPickedFolder(String v) =>
      _setting.put(SettingBoxKey.musicPickedFolder, v);

  // 洛雪音源：元数据列表 JSON 串（js 原文在 appSupport/lx_sources/），
  // LxSourceService 消费
  static String get lxMusicSources =>
      _setting.get(SettingBoxKey.lxMusicSources, defaultValue: '');

  static set lxMusicSources(String v) =>
      _setting.put(SettingBoxKey.lxMusicSources, v);

  /// 当前使用音源 id（'' = 未选，解析取首个启用源优先）
  static String get lxCurrentSourceId =>
      _setting.get(SettingBoxKey.lxCurrentSourceId, defaultValue: '');

  static set lxCurrentSourceId(String v) =>
      _setting.put(SettingBoxKey.lxCurrentSourceId, v);

  /// 洛雪点播默认音质（128k/320k/flac，默认 320k）
  static String get lxMusicQuality =>
      _setting.get(SettingBoxKey.lxMusicQuality, defaultValue: '320k');

  static set lxMusicQuality(String v) =>
      _setting.put(SettingBoxKey.lxMusicQuality, v);

  /// 歌词字号倍率（0.8~1.4，默认 1.0）
  static double get musicLyricFontScale =>
      (_setting.get(SettingBoxKey.musicLyricFontScale, defaultValue: 1.0)
              as num)
          .toDouble()
          .clamp(0.8, 1.4);

  static set musicLyricFontScale(double v) =>
      _setting.put(SettingBoxKey.musicLyricFontScale, v.clamp(0.8, 1.4));

  /// 进播放页默认显示歌词（默认关）
  static bool get musicLyricDefaultShow =>
      _setting.get(SettingBoxKey.musicLyricDefaultShow, defaultValue: false);

  static set musicLyricDefaultShow(bool v) =>
      _setting.put(SettingBoxKey.musicLyricDefaultShow, v);

  /// 下载音质（'' = 跟随点播音质）
  static String get musicDownloadQuality =>
      _setting.get(SettingBoxKey.musicDownloadQuality, defaultValue: '');

  static set musicDownloadQuality(String v) =>
      _setting.put(SettingBoxKey.musicDownloadQuality, v);

  /// 同时下载任务数（1~3，默认 1）
  static int get musicDownloadConcurrency =>
      (_setting.get(SettingBoxKey.musicDownloadConcurrency, defaultValue: 1)
              as num)
          .toInt()
          .clamp(1, 3);

  static set musicDownloadConcurrency(int v) =>
      _setting.put(SettingBoxKey.musicDownloadConcurrency, v.clamp(1, 3));

  /// 仅 WiFi 下载（默认关）
  static bool get musicDownloadWifiOnly =>
      _setting.get(SettingBoxKey.musicDownloadWifiOnly, defaultValue: false);

  static set musicDownloadWifiOnly(bool v) =>
      _setting.put(SettingBoxKey.musicDownloadWifiOnly, v);

  /// 自建歌单 JSON 串，MusicUserLibraryService 消费
  static String get musicUserPlaylists =>
      _setting.get(SettingBoxKey.musicUserPlaylists, defaultValue: '');

  static set musicUserPlaylists(String v) =>
      _setting.put(SettingBoxKey.musicUserPlaylists, v);

  /// 音乐播放历史 JSON 串，MusicUserLibraryService 消费
  static String get musicPlayHistory =>
      _setting.get(SettingBoxKey.musicPlayHistory, defaultValue: '');

  static set musicPlayHistory(String v) =>
      _setting.put(SettingBoxKey.musicPlayHistory, v);

  static bool get pipNoDanmaku =>
      _setting.get(SettingBoxKey.pipNoDanmaku, defaultValue: false);

  // ===== 字幕 =====
  static double get subtitleFontScale =>
      _setting.get(SettingBoxKey.subtitleFontScale, defaultValue: 1.0);

  static double get subtitleFontScaleFS =>
      _setting.get(SettingBoxKey.subtitleFontScaleFS, defaultValue: 1.5);

  static int get subtitlePaddingH =>
      _setting.get(SettingBoxKey.subtitlePaddingH, defaultValue: 24);

  static int get subtitlePaddingB =>
      _setting.get(SettingBoxKey.subtitlePaddingB, defaultValue: 24);

  static double get subtitleBgOpacity =>
      _setting.get(SettingBoxKey.subtitleBgOpacity, defaultValue: 0.67);

  static double get subtitleStrokeWidth =>
      _setting.get(SettingBoxKey.subtitleStrokeWidth, defaultValue: 2.0);

  static int get subtitleFontWeight =>
      _setting.get(SettingBoxKey.subtitleFontWeight, defaultValue: 5);

  /// 字幕文字颜色（ARGB；默认白。SUBTITLE-DESIGN.md §六增补）
  static int get subtitleTextColor =>
      _setting.get(SettingBoxKey.subtitleTextColor, defaultValue: 0xFFFFFFFF);

  /// 底部边距附加偏移（-100~+200，覆盖「字幕压画面主体」场景）
  static int get subtitlePosOffset =>
      _setting.get(SettingBoxKey.subtitlePosOffset, defaultValue: 0);

  /// assrt（射手字幕）在线搜索 token（§7.4）
  static String get subtitleSearchToken =>
      _setting.get(SettingBoxKey.subtitleSearchToken, defaultValue: '');

  static set subtitleSearchToken(String v) => _setting.put(
      SettingBoxKey.subtitleSearchToken, v);

  /// 源侧 subs 协议字幕自动挂载（§九 P2，默认开）
  static bool get subtitleAutoLoadProtocol =>
      _setting.get(SettingBoxKey.subtitleAutoLoadProtocol, defaultValue: true);

  // ===== 弹幕 =====
  static bool get enableShowDanmaku =>
      _setting.get(SettingBoxKey.enableShowDanmaku, defaultValue: true);

  static bool get enableShowLiveDanmaku =>
      _setting.get(SettingBoxKey.enableShowLiveDanmaku, defaultValue: true);

  static bool get enableTapDm =>
      _setting.get(SettingBoxKey.enableTapDm, defaultValue: true);

  static bool get mergeDanmaku =>
      _setting.get(SettingBoxKey.mergeDanmaku, defaultValue: false);

  static bool get showVipDanmaku =>
      _setting.get(SettingBoxKey.showVipDanmaku, defaultValue: true);
  static bool get danmakuFixedV =>
      _setting.get(SettingBoxKey.danmakuFixedV, defaultValue: false);

  static bool get danmakuStatic2Scroll =>
      _setting.get(SettingBoxKey.danmakuStatic2Scroll, defaultValue: false);

  static int get danmakuWeight =>
      _setting.get(SettingBoxKey.danmakuWeight, defaultValue: 0);

  static Set<int> get danmakuBlockType => Set<int>.from(
    _setting.get(SettingBoxKey.danmakuBlockType, defaultValue: const <int>{}),
  );

  static num get maxCacheSize =>
      _setting.get(SettingBoxKey.maxCacheSize) ?? 1 << 30;

  static double get danmakuOpacity =>
      _setting.get(SettingBoxKey.danmakuOpacity, defaultValue: 1.0);

  static double get danmakuFontScale => _setting.get(
    SettingBoxKey.danmakuFontScale,
    defaultValue: PlatformUtils.isMobile ? 1.0 : 1.4,
  );

  static double get danmakuFontScaleFS => _setting.get(
    SettingBoxKey.danmakuFontScaleFS,
    defaultValue: PlatformUtils.isMobile ? 1.2 : 1.7,
  );

  static int get danmakuFontWeight => _setting.get(
    SettingBoxKey.danmakuFontWeight,
    defaultValue: PlatformUtils.isMobile ? 5 : 6,
  );

  static double get danmakuLineHeight =>
      _setting.get(SettingBoxKey.danmakuLineHeight, defaultValue: 1.6);

  static double get danmakuShowArea =>
      _setting.get(SettingBoxKey.danmakuShowArea, defaultValue: 0.5);

  static double get danmakuDuration =>
      _setting.get(SettingBoxKey.danmakuDuration, defaultValue: 7.0);

  static double get danmakuStaticDuration =>
      _setting.get(SettingBoxKey.danmakuStaticDuration, defaultValue: 4.0);

  static bool get danmakuMassiveMode =>
      _setting.get(SettingBoxKey.danmakuMassiveMode, defaultValue: false);

  static double get danmakuStrokeWidth => _setting.get(
    SettingBoxKey.danmakuStrokeWidth,
    defaultValue: PlatformUtils.isMobile ? 1.5 : 2.5,
  );

  // ===== 弹幕颜色（2026-09-21 用户需求） =====
  /// 颜色模式：`origin` 原色（用弹幕自带的 color 字段，默认）/ `fixed`
  /// 固定色 / `random` 每条从色板随机。存字符串而非 int 便于将来扩展
  /// （如「按发送者着色」），且值本身可读、便于排查。
  static String get danmakuColorMode => _setting.get(
        SettingBoxKey.danmakuColorMode,
        defaultValue: DanmakuColorMode.origin,
      );

  static void setDanmakuColorMode(String v) =>
      _setting.put(SettingBoxKey.danmakuColorMode, v);

  /// 固定色模式下使用的颜色（ARGB int）。默认白色——弹幕在多数画面上可读。
  static int get danmakuFixedColor => _setting.get(
        SettingBoxKey.danmakuFixedColor,
        defaultValue: 0xFFFFFFFF,
      );

  static void setDanmakuFixedColor(int v) =>
      _setting.put(SettingBoxKey.danmakuFixedColor, v);

  /// 弹幕时间偏移（秒，-10..+10）：弹幕与画面整体对不齐时的校准量。
  /// 正 = 弹幕延后出现（源侧弹幕偏早），负 = 提前。解析时统一加到每条上。
  static double get danmakuTimeOffset => (_setting.get(
            SettingBoxKey.danmakuTimeOffset,
            defaultValue: 0.0,
          ) as num)
      .toDouble();

  static void setDanmakuTimeOffset(double v) =>
      _setting.put(SettingBoxKey.danmakuTimeOffset, v.clamp(-10.0, 10.0));

  // ===== 手势/滑动手感 =====
  static bool get useRelativeSlide =>
      _setting.get(SettingBoxKey.useRelativeSlide, defaultValue: false);

  static int get sliderDuration =>
      _setting.get(SettingBoxKey.sliderDuration, defaultValue: 90);

  static double get deviceTouchSlop => kTouchSlop;

  static double get touchSlopH => _setting.get(
    SettingBoxKey.touchSlopH,
    defaultValue: deviceTouchSlop + 6.0,
  );

  static List<double> get springDescription => List<double>.from(
    _setting.get(SettingBoxKey.springDescription) ??
        const [1.0, 438.64908449286037, 41.88790204786391],
  );

  // ===== 图片 =====
  static int get picQuality =>
      _setting.get(SettingBoxKey.defaultPicQa, defaultValue: 10);

  static double get smallCardWidth =>
      _setting.get(SettingBoxKey.smallCardWidth, defaultValue: 240.0);

  /// 图片下载并发数（P0-3：唯一事实源——Dart 下载队列并发与 Android
  /// 原生线程池尺寸都跟随此值；2.1.12 起同一图床另有 4 路上限，见
  /// T4ImageCache._maxPerHost）。热切换原生池由设置页
  /// 回调调 T4ImageCache.syncNativeWorkers（本文件不 import image_cache，
  /// 防依赖成环）
  static int get imageWorkers =>
      _setting.get(SettingBoxKey.imageWorkers, defaultValue: 16);

  static void setImageWorkers(int v) =>
      _setting.put(SettingBoxKey.imageWorkers, v.clamp(1, 16));

  /// QJS 引擎进程隔离开关（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md
  /// Phase B）。**2026-10-15 起默认 true（常态化）**：dr2/cat/dr3 全部源
  /// 引擎跑在 :qjs 子进程——主进程零 qjs FFI 栈，坏源 unwind 重入
  /// SIGABRT（检测高频实锤）物理消失；per-context 回调表（2026-09-20）+
  /// 多实例并发（2026-10-14 d6c89f5b）+ ext 预取宿主化已消除历史灰度
  /// 阻碍。false=回落进程内执行（应急通道）。
  static bool get qjsIpcEnabled =>
      _setting.get(SettingBoxKey.qjsIpcEnabled, defaultValue: true);

  static void setQjsIpcEnabled(bool v) =>
      _setting.put(SettingBoxKey.qjsIpcEnabled, v);

  /// 解码闸门（M1b/T8，docs/infra/IMAGE-PY-PERF-DEV-PLAN.md §4）：
  /// 限制在途解码数并按帧错峰放行，削平「N 张图同刻提交解码」的帧尖峰。
  /// **默认关**——T8 前置要求先跑 E3 并发扫描（imageWorkers=4/8/16 对照
  /// 帧时间 p95）确认收益；文档 D7 明确「无显著差异则不开，先合会拖住 M1a
  /// 的纯收益」。此处只留实现与开关，启用由 E3 数据决定。
  static bool get imageDecodeGate =>
      _setting.get(SettingBoxKey.imageDecodeGate, defaultValue: false);

  static void setImageDecodeGate(bool v) =>
      _setting.put(SettingBoxKey.imageDecodeGate, v);

  /// 每帧最多放行的解码数（T8 §3「每帧最多放行 1–2 张」默认 2）
  static int get imageDecodeGatePerFrame => _setting
      .get(SettingBoxKey.imageDecodeGatePerFrame, defaultValue: 2)
      .clamp(1, 8);

  /// 图片磁盘缓存上限 MB（P1-4：超限按最久未访问淘汰，30 天未访问清理）
  static int get diskCacheMaxMb =>
      _setting.get(SettingBoxKey.diskCacheMaxMb, defaultValue: 512);

  static void setDiskCacheMaxMb(int v) =>
      _setting.put(SettingBoxKey.diskCacheMaxMb, v.clamp(128, 2048));

  // ===== 播放偏好（video box） =====
  static int get cacheVideoFit =>
      _video.get(VideoBoxKey.cacheVideoFit, defaultValue: 1);

  static PlayRepeat get playRepeat => PlayRepeat.values[_video.get(
    VideoBoxKey.playRepeat,
    defaultValue: PlayRepeat.pause.index,
  )];

  static double get playSpeedDefault =>
      _video.get(VideoBoxKey.playSpeedDefault, defaultValue: 1.0);

  static double get longPressSpeedDefault =>
      _video.get(VideoBoxKey.longPressSpeedDefault, defaultValue: 3.0);

  static List<double> get speedList => List<double>.from(
    _video.get(
      VideoBoxKey.speedsList,
      defaultValue: const [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0],
    ),
  );

  // ===== 窗口 =====
  static List<double>? get windowPosition =>
      _setting.get(SettingBoxKey.windowPosition);

  static set windowPosition(List<double> v) =>
      _setting.put(SettingBoxKey.windowPosition, v);

  static List<double>? get windowSize =>
      _setting.get(SettingBoxKey.windowSize);

  static set windowSize(List<double> v) =>
      _setting.put(SettingBoxKey.windowSize, v);

  static bool get isWindowMaximized =>
      _setting.get(SettingBoxKey.isWindowMaximized, defaultValue: false);

  static set isWindowMaximized(bool v) =>
      _setting.put(SettingBoxKey.isWindowMaximized, v);

  /// 关闭窗口时最小化到托盘（Windows；默认开启——进程与服务保持运行，
  /// 托盘菜单「退出」才完整清算退出）
  static bool get closeToTray =>
      _setting.get(SettingBoxKey.closeToTray, defaultValue: true);

  static set closeToTray(bool v) => _setting.put(SettingBoxKey.closeToTray, v);

  /// 托盘首次提示是否已展示
  static bool get trayHintShown =>
      _setting.get(SettingBoxKey.trayHintShown, defaultValue: false);

  static set trayHintShown(bool v) =>
      _setting.put(SettingBoxKey.trayHintShown, v);

  // ===== 网络 =====
  static bool get enableHttp2 =>
      _setting.get(SettingBoxKey.enableHttp2, defaultValue: true);

  static bool get badCertificateCallback => _setting.get(
    SettingBoxKey.badCertificateCallback,
    defaultValue: false,
  );

  static int get requestTimeout =>
      _setting.get(SettingBoxKey.requestTimeout, defaultValue: 30);

  static int get retryCount =>
      _setting.get(SettingBoxKey.retryCount, defaultValue: 2);

  static int get retryDelay =>
      _setting.get(SettingBoxKey.retryDelay, defaultValue: 500);

  // ===== DsPlayer T4 专属 =====
  /// mpv 渲染模式：false=软件渲染（默认，兼容黑屏机器），true=硬件 D3D11
  static bool get hwRender =>
      _setting.get(SettingBoxKey.hwRender, defaultValue: false);

  /// 后台播放前台服务：锁屏/切后台保活（听歌场景），默认关
  /// 匿名使用统计开关（2026-10-20 用户拍板：默认开启）。
  /// （2026-12-03 用户决定拿掉匿名统计：上报已在 `TrafficStat.enabled`
  /// 侧恒关；本 getter 保留作兼容，读到的旧值不再生效。）
  ///
  /// **读写口径（2026-10-20 二次拍板）**：该开关只对**已授权**用户展示与
  /// 生效；未授权用户的数据页不显示它，且统计恒开（不可关闭）。
  /// 判定收口在 `TrafficStat.enabled`（读取侧），本 getter 只表达用户
  /// 存储的偏好原值，**不要**在业务层直接读它做上报判据。
  static bool get trafficStatEnabled => _setting.get(
        SettingBoxKey.trafficStatEnabled,
        defaultValue: true,
      );

  /// 改变匿名统计开关（开启后下一次功能埋点才会真正上报——零调度设计）
  static void setTrafficStatEnabled(bool v) =>
      _setting.put(SettingBoxKey.trafficStatEnabled, v);

  static bool get backgroundPlay =>
      _setting.get(SettingBoxKey.backgroundPlay, defaultValue: false);

  /// 童锁：功能已于 2026-12-03 拿掉（启动锁页、开关、验证页全删）。
  /// 本 getter/setter 保留作兼容（facade 只加不删），读到的旧值不再生效。
  static bool get childLockEnabled =>
      _setting.get(SettingBoxKey.childLockEnabled, defaultValue: true);

  static set childLockEnabled(bool v) =>
      _setting.put(SettingBoxKey.childLockEnabled, v);

  /// py 源写入权限开关（docs/plugin/PY-FS-GUARD-DESIGN.md §三）：默认关=
  /// fs_guard hard 拦截越界写删；开=off 全放行（恢复无守卫的原始代码能力，
  /// 仍受 OS 零存储权限约束——sdcard 公共区任何状态下都写不了）
  static bool get pyWriteGrant => _setting.get(SettingBoxKey.pyWriteGrant, defaultValue: false);

  static set pyWriteGrant(bool v) => _setting.put(SettingBoxKey.pyWriteGrant, v);

  /// py 插件抗杀保活开关：默认关（维持后台压权语义，UI 优先）；开=绑定去
  /// BIND_NOT_FOREGROUND 换 BIND_IMPORTANT，插件进程重要性≥宿主前台，激进
  /// ROM（荣耀/华为冻结、MIUI 清理）不再中途冻杀 py 进程。代价是插件调度
  /// 类进前台组——py 重活仍由插件侧 Binder 线程 THREAD_PRIORITY_BACKGROUND
  /// 让路 UI，但低端机真机回归流畅度后再考虑默认化
  static bool get pyKeepAlive => _setting.get(SettingBoxKey.pyKeepAlive, defaultValue: false);

  static set pyKeepAlive(bool v) => _setting.put(SettingBoxKey.pyKeepAlive, v);

  /// 文件浏览器式源的视图偏好（docs/ui/FOLDER-UI-REDESIGN.md §4.2）：
  /// 'list' | 'grid'，全局单键（文件源共享习惯，不按源分叉）
  static String get folderViewMode =>
      _setting.get(SettingBoxKey.folderViewMode, defaultValue: 'list');

  static set folderViewMode(String v) => _setting.put(SettingBoxKey.folderViewMode, v);

  /// 沙盒内软件包源偏好（SandboxAptMirror.name；缺省 'huawei'=华为云——
  /// 2026-10-17 用户真机实证清华对 apk fetch 拒绝、华为云跑通后拍板默认）
  static String get sandboxAptMirror =>
      _setting.get(SettingBoxKey.sandboxAptMirror, defaultValue: 'huawei');

  static set sandboxAptMirror(String v) =>
      _setting.put(SettingBoxKey.sandboxAptMirror, v);

  // ===== 编程调试（docs/plugin/PLAYGROUND-DESIGN.md §十二.7）=====

  /// .js 运行时选择（auto/qjs/node，按语言维度记忆上次选择）
  static String get playgroundRuntimeJs =>
      _setting.get(SettingBoxKey.playgroundRuntimeJs, defaultValue: 'auto');

  static set playgroundRuntimeJs(String v) =>
      _setting.put(SettingBoxKey.playgroundRuntimeJs, v);

  /// php / py 运行时档位（现仅 auto，留键位）
  static String get playgroundRuntimePhp =>
      _setting.get(SettingBoxKey.playgroundRuntimePhp, defaultValue: 'auto');

  static set playgroundRuntimePhp(String v) =>
      _setting.put(SettingBoxKey.playgroundRuntimePhp, v);

  static String get playgroundRuntimePy =>
      _setting.get(SettingBoxKey.playgroundRuntimePy, defaultValue: 'auto');

  static set playgroundRuntimePy(String v) =>
      _setting.put(SettingBoxKey.playgroundRuntimePy, v);

  /// 编辑器字号（10–16sp，等宽）
  static double get playgroundFontSize =>
      _setting.get(SettingBoxKey.playgroundFontSize, defaultValue: 12.0);

  static set playgroundFontSize(double v) =>
      _setting.put(SettingBoxKey.playgroundFontSize, v);

  /// 软换行开关（默认关：横向滚动对齐代码行语义）
  static bool get playgroundSoftWrap =>
      _setting.get(SettingBoxKey.playgroundSoftWrap, defaultValue: false);

  static set playgroundSoftWrap(bool v) =>
      _setting.put(SettingBoxKey.playgroundSoftWrap, v);

  /// 二进制服务插件启停（per 插件名；关 = 停用 + 立即 stop 运行中进程 +
  /// autoStart 跳过；开 = 恢复可用但不自动拉起）
  static bool binaryPluginEnabled(String name) =>
      _setting.get('${SettingBoxKey.binaryPluginEnabled}:$name', defaultValue: true);

  static void setBinaryPluginEnabled(String name, bool v) =>
      _setting.put('${SettingBoxKey.binaryPluginEnabled}:$name', v);

  /// drpy3 引擎 store 快照（源内 KV，Drpy3Service shutdown 导出 / 启动恢复，
  /// hosts/fjs/APK接入指南.md §5.1；close 即丢所以必须先 export）。
  /// 单引擎时代遗留全局键（2026-09-30 起不再写入，仅作 per-key 无快照时的兜底恢复源）。
  static String get drpy3StoreSnapshot =>
      _setting.get(SettingBoxKey.drpy3StoreSnapshot, defaultValue: '');

  static set drpy3StoreSnapshot(String v) => _setting.put(SettingBoxKey.drpy3StoreSnapshot, v);

  /// drpy3 store 快照 per-source 版（每源独立 runtime 后按源 key 落盘，
  /// `{key: json}` JSON 串）
  static String get drpy3StoreSnapshots =>
      _setting.get(SettingBoxKey.drpy3StoreSnapshots, defaultValue: '');

  static set drpy3StoreSnapshots(String v) => _setting.put(SettingBoxKey.drpy3StoreSnapshots, v);

  /// 本地网关 MCP 服务的访问 token（首启生成，docs/infra/LOCAL-PROXY-MCP-DESIGN.md §6.2）
  static String get mcpToken =>
      _setting.get(SettingBoxKey.mcpToken, defaultValue: '');

  static set mcpToken(String v) => _setting.put(SettingBoxKey.mcpToken, v);

  /// aichat 局域网页面自动注入 MCP token（AICHAT-REMOTE-DESIGN §5.1）：
  /// 开 = 浏览器打开 /aichat 即开即用；关 = 只注入 LLM 出口地址，
  /// token 由使用者在 NextChat 设置里手填。
  static bool get aiChatAutoToken =>
      _setting.get(SettingBoxKey.aiChatAutoToken, defaultValue: true);

  static set aiChatAutoToken(bool v) => _setting.put(SettingBoxKey.aiChatAutoToken, v);

  /// MCP 控制类工具开关（AICHAT-REMOTE-DESIGN §4.4）：
  /// 关 = app_action/ui_tap/ui_list/app_dump/app_screenshot 从 tools/list
  /// 消失且调用被拒（只读源调试七件套不受控）。
  static bool get mcpControlEnabled =>
      _setting.get(SettingBoxKey.mcpControlEnabled, defaultValue: true);

  static set mcpControlEnabled(bool v) => _setting.put(SettingBoxKey.mcpControlEnabled, v);

  /// 壳转 T4 服务总开关（docs/lab/SHELL-TO-T4-DESIGN.md §六）：关 =
  /// `/t4.json` 与 `/t4/<key>` 两端点 404。默认开（与 /api 源代理同水位）
  static bool get shellT4Enabled =>
      _setting.get(SettingBoxKey.shellT4Enabled, defaultValue: true);

  static set shellT4Enabled(bool v) => _setting.put(SettingBoxKey.shellT4Enabled, v);

  /// 壳转 T4 参与转换的 siteKey 集合（生成时与现存 activeSites 交集，
  /// 源删除自动容错）
  static List<String> get shellT4Keys =>
      (_setting.get(SettingBoxKey.shellT4Keys) as List?)
          ?.cast<String>()
          .toList() ??
      const [];

  static set shellT4Keys(List<String> v) =>
      _setting.put(SettingBoxKey.shellT4Keys, v);

  /// py 引擎源并发上限（聚合搜索/源检测 py 桶共用；0-32，默认 8，
  /// 0 视为 1 串行——插件卡操作列滑块配置，2026-10-14 用户需求）
  static int get pyEngineConcurrency {
    final raw = _setting.get(SettingBoxKey.pyEngineConcurrency, defaultValue: 8);
    final v = raw is int ? raw : 8;
    return v <= 0 ? 1 : v.clamp(1, 32);
  }

  static set pyEngineConcurrency(int v) =>
      _setting.put(SettingBoxKey.pyEngineConcurrency, v.clamp(0, 32));

  /// 原始存储值（0-32，UI 滑块回显用；消费走归一版）
  static int get pyEngineConcurrencyRaw =>
      _setting.get(SettingBoxKey.pyEngineConcurrency, defaultValue: 8)
          as int? ??
      8;

  /// qjs 引擎源并发上限（聚合搜索/源检测 qjs 桶/引擎池容量共用；
  /// 0-32，默认 8，0 视为 1 串行；压测背书：8/16 存活、32 触 unwind 边界）
  static int get qjsEngineConcurrency {
    final raw = _setting.get(SettingBoxKey.qjsEngineConcurrency, defaultValue: 8);
    final v = raw is int ? raw : 8;
    return v <= 0 ? 1 : v.clamp(1, 32);
  }

  static set qjsEngineConcurrency(int v) =>
      _setting.put(SettingBoxKey.qjsEngineConcurrency, v.clamp(0, 32));

  /// 原始存储值（0-32，UI 滑块回显用；消费走归一版）
  static int get qjsEngineConcurrencyRaw =>
      _setting.get(SettingBoxKey.qjsEngineConcurrency, defaultValue: 8)
          as int? ??
      8;

  /// 电视最后观看频道名（2026-09-12 频道记忆机制）：实时落盘，电视播放器
  /// 销毁/重进 tab/换源后按名恢复；找不到（换源）回落第一个频道
  static String get liveLastChannel =>
      _setting.get(SettingBoxKey.liveLastChannel, defaultValue: '');

  static set liveLastChannel(String v) => _setting.put(SettingBoxKey.liveLastChannel, v);

  /// py 源分类页翻页预取（后台预拉下一页进结果缓存，翻页秒开但每次
  /// 多一次引擎真实爬取），默认关；推荐页（tid 空）永不预取
  static bool get pyPrefetchEnabled =>
      _setting.get(SettingBoxKey.pyPrefetch, defaultValue: false);

  static set pyPrefetchEnabled(bool v) =>
      _setting.put(SettingBoxKey.pyPrefetch, v);

  /// 播放内核（KernelId.name 序列化，与历史存储值 'mpv'/'exo' 零迁移）。
  /// 平台-内核矩阵（桌面恒 MPV / Android 缺省 Exo）唯一表达在
  /// [KernelId.platformDefault]，此处只做存储读取与未知值防御。
  static KernelId get playerKernel =>
      KernelId.parse(_setting.get(SettingBoxKey.playerKernel) as String?);

  static set playerKernel(KernelId k) =>
      _setting.put(SettingBoxKey.playerKernel, k.name);

  /// Exo 解码方式偏好（docs/player/EXO-DECODER-MODE-DESIGN.md §4）：auto=硬解优先
  /// （默认，D4 回退不变）、hw=硬解优先+失败回退明示、sw=软解置前。
  /// 全局持久、仅 Exo 内核消费；未知值防御回 auto。
  static String get exoDecoderMode ///
  {
    final v = _setting.get(SettingBoxKey.exoDecoderMode) as String?;
    return const ['auto', 'hw', 'sw'].contains(v) ? v! : 'auto';
  }

  static set exoDecoderMode(String mode) =>
      _setting.put(SettingBoxKey.exoDecoderMode, mode);

  static int get skipHeadSeconds =>
      _setting.get(SettingBoxKey.skipHeadSeconds, defaultValue: 0);

  static int get skipTailSeconds =>
      _setting.get(SettingBoxKey.skipTailSeconds, defaultValue: 0);

  static bool get autoNextEpisode =>
      _setting.get(SettingBoxKey.autoNextEpisode, defaultValue: true);

  /// 播放失败自动切换内核（D2 Exo→MPV 静默降级 + 会话记忆快路径共用闸门；
  /// 关闭后播放失败直接落错误态，便于暴露 Exo 播放问题本身），默认开
  static bool get autoSwitchKernel =>
      _setting.get(SettingBoxKey.autoSwitchKernel, defaultValue: true);

  static set autoSwitchKernel(bool v) =>
      _setting.put(SettingBoxKey.autoSwitchKernel, v);

  /// 预解析下一集直链（切集免解析等待，仅直链源生效），默认开保持现状
  static bool get preloadNextEpisode =>
      _setting.get(SettingBoxKey.preloadNextEpisode, defaultValue: true);

  /// 刷剧模式入口总开关（docs/ui/BINGE-WATCH-DESIGN.md §3.5），默认开
  static bool get bingeEnabled =>
      _setting.get(SettingBoxKey.bingeEnabled, defaultValue: true);

  static set bingeEnabled(bool v) =>
      _setting.put(SettingBoxKey.bingeEnabled, v);

  /// 播放循环模式（PlayRepeatMode index）；-1 = 从未设置过（由 autoNextEpisode 推导）
  static int get playRepeatMode =>
      _setting.get(SettingBoxKey.playRepeatMode, defaultValue: -1);

  static void setPlayRepeatMode(int v) =>
      _setting.put(SettingBoxKey.playRepeatMode, v);

  /// 记住手动倍速（菜单变速写回 playSpeedDefault，长按临时倍速不受影响）
  static bool get rememberSpeed =>
      _setting.get(SettingBoxKey.rememberSpeed, defaultValue: true);

  static String get snifferMode =>
      _setting.get(SettingBoxKey.snifferMode, defaultValue: 'external');

  static String get snifferUrl =>
      _setting.get(SettingBoxKey.snifferUrl, defaultValue: '');

  static int get snifferTimeoutMs =>
      _setting.get(SettingBoxKey.snifferTimeoutMs, defaultValue: 15000);

  /// 实验室嗅探测试模式：true = 前台可交互 WebView（手动点播放触发资源
  /// 加载后才嗅得到，如播放器被站长加密的站），false = 后台屏外嗅探
  /// （默认，2026-10-17 用户需求）
  static bool get labSniffForeground =>
      _setting.get(SettingBoxKey.labSniffForeground, defaultValue: false);

  static Future<void> setLabSniffForeground(bool v) =>
      _setting.put(SettingBoxKey.labSniffForeground, v);

  static bool get proxyPlayEnabled =>
      _setting.get(SettingBoxKey.proxyPlayEnabled, defaultValue: false);

  /// m3u8 智能去广告（FIXAD-M3U8-DESIGN）：默认关；依赖 QJS 插件
  static bool get m3u8FixAd =>
      _setting.get(SettingBoxKey.m3u8FixAd, defaultValue: false);

  /// 极速播放（2026-10-17）：默认关；依赖 mediaProxy 插件（health 探活）
  static bool get fastPlay =>
      _setting.get(SettingBoxKey.fastPlay, defaultValue: false);

  /// 本地源限速档位（LocalSourceLimit.index；缺省 0=性能优先）
  static int get localSourceLimit =>
      _setting.get(SettingBoxKey.localSourceLimit, defaultValue: 0);

  static String get proxyPlayTemplate => _setting.get(
    SettingBoxKey.proxyPlayTemplate,
    defaultValue:
        '{host}/unified-proxy/proxy?form=base64&auth=drpys&url={url_b64}&headers={headers_b64}&type={type}',
  );

  /// 上次手选解析器 id（docs/t4/PARSE-MANAGE-DESIGN.md §2.2，读写收口 ParseManager）
  static String? get parserLastSelected =>
      _setting.get(SettingBoxKey.parserLastSelected)?.toString();

  static void setParserLastSelected(String? id) =>
      _setting.put(SettingBoxKey.parserLastSelected, id);

  // ===== 全局 EPG 服务（docs/player/EPG-SERVICE-DESIGN.md，2026-10-16）=====
  /// 内置预置：51zmt 逐频道（老张 EPG DIYP 接口）——**实测默认**
  /// （2026-10-16 当贝盒子直连 RTT 15ms、CCTV 全系列真实节目单；
  /// 带后缀频道名靠清名重试 + 前缀模糊兼容）
  static const String kEpg51zmtDiyp =
      'https://epg.51zmt.top:8001/api/diyp/?ch={name}&date={date}';
  /// 内置预置：51zmt 全量 XMLTV（gzip；101 频道覆盖央视/卫视，靠三级
  /// 匹配 + 前缀模糊对表）
  static const String kEpg51zmtFull = 'https://epg.51zmt.top:8001/e.xml.gz';
  /// 内置预置：112114 逐频道（TVBox 生态最常用、名称容忍度好）——
  /// 2026-10-16 实测当贝盒子直连 HTTP 超时（PC 需代理才通）：保留为
  /// 备选（部分网络/宽带可达），不作默认
  static const String kEpg112114 = 'https://epg.112114.xyz/?ch={name}&date={date}';
  /// 内置预置：本机自建服务（epg-tool 插件包，market id `epg-tool`）——
  /// php -S 固定 5678；未装插件时查询全失败经占位拦截/异常路径静默
  /// 跳过（候选链逐级尝试语义不变），装后即生效
  static const String kEpgLocalService =
      'http://127.0.0.1:5678/index.php?ch={name}&date={date}';

  /// 全局 EPG 兜底源：键缺省 = 内置 51zmt 逐频道（实测直连稳定）；
  /// '' = 关闭；其余 = 预设/自定义模板（EPG 候选链：源自配 > m3u url-tvg
  /// > 本项，前两者失败时本项兜底——「稳定 EPG 服务」语义）
  static String get epgGlobalUrl {
    final v = _setting.get(SettingBoxKey.epgGlobalUrl);
    if (v == null) return kEpg51zmtDiyp;
    return v.toString().trim();
  }

  static set epgGlobalUrl(String v) =>
      _setting.put(SettingBoxKey.epgGlobalUrl, v.trim());

  /// EPG 跟随电视源（缺省 true；false = 仅用所选源，忽略电视源自带 EPG）
  static bool get epgFollowInterface =>
      _setting.get(SettingBoxKey.epgFollowInterface, defaultValue: true);

  static set epgFollowInterface(bool v) =>
      _setting.put(SettingBoxKey.epgFollowInterface, v);


  // ===== 悬浮日志（docs/infra/LOGGER-DESIGN.md）=====
  static bool get logEnabled =>
      _setting.get(SettingBoxKey.logEnabled, defaultValue: false);

  static set logEnabled(bool v) =>
      _setting.put(SettingBoxKey.logEnabled, v);

  static bool get logAudit =>
      _setting.get(SettingBoxKey.logAudit, defaultValue: false);

  static set logAudit(bool v) => _setting.put(SettingBoxKey.logAudit, v);

  static bool get logAuditUnlocked =>
      _setting.get(SettingBoxKey.logAuditUnlocked, defaultValue: false);

  static set logAuditUnlocked(bool v) =>
      _setting.put(SettingBoxKey.logAuditUnlocked, v);

  /// 运行日志弹层自动滚动（各处日志共用；默认开）
  static bool get logSheetAutoScroll =>
      _setting.get(SettingBoxKey.logSheetAutoScroll, defaultValue: true);

  static set logSheetAutoScroll(bool v) =>
      _setting.put(SettingBoxKey.logSheetAutoScroll, v);

  /// 采集级别下限覆盖值（LogLevel.index；-1 = 跟随运行时默认：
  /// debug 全收 / release 从 INFO 起，HARMONY-DIAG-DESIGN §3.1——
  /// 用户在关于页显式选过级别才落 >=0 的覆盖值）
  static int get logLevel =>
      _setting.get(SettingBoxKey.logLevel, defaultValue: -1);

  static set logLevel(int v) => _setting.put(SettingBoxKey.logLevel, v);

  /// 悬浮按钮位置（相对比例 [dx, dy]）
  static List<double>? get logFabPos {
    final v = _setting.get(SettingBoxKey.logFabPos);
    if (v is List && v.length >= 2) return List<double>.from(v);
    return null;
  }

  static set logFabPos(List<double>? v) =>
      _setting.put(SettingBoxKey.logFabPos, v);

  /// 日志窗 rect（相对比例 [dx, dy, w/W, h/H]）
  static List<double>? get logWinRect {
    final v = _setting.get(SettingBoxKey.logWinRect);
    if (v is List && v.length >= 4) return List<double>.from(v);
    return null;
  }

  static set logWinRect(List<double>? v) =>
      _setting.put(SettingBoxKey.logWinRect, v);

  /// 日志窗档位（mini/half/large/full/custom）
  static String get logWinPreset =>
      _setting.get(SettingBoxKey.logWinPreset, defaultValue: 'half');

  static set logWinPreset(String v) =>
      _setting.put(SettingBoxKey.logWinPreset, v);

  /// 日志窗模式（pro=专业/simple=精简）
  static String get logWinMode =>
      _setting.get(SettingBoxKey.logWinMode, defaultValue: 'pro');

  static set logWinMode(String v) =>
      _setting.put(SettingBoxKey.logWinMode, v);

  static int get logFontSize =>
      _setting.get(SettingBoxKey.logFontSize, defaultValue: 1);

  static set logFontSize(int v) =>
      _setting.put(SettingBoxKey.logFontSize, v.clamp(0, 2));

  static int get logOpacity =>
      _setting.get(SettingBoxKey.logOpacity, defaultValue: 2);

  static set logOpacity(int v) =>
      _setting.put(SettingBoxKey.logOpacity, v.clamp(0, 2));

  static int get logBuffer =>
      _setting.get(SettingBoxKey.logBuffer, defaultValue: 2);

  static set logBuffer(int v) =>
      _setting.put(SettingBoxKey.logBuffer, v.clamp(0, 3));

  // ===== 首页内容源模式（2026-10-20）=====

  /// 首页内容源模式：`follow`（跟随点播源，**默认**）/
  /// `custom`（自定义源，即 homeSiteKey）。
  ///
  /// 默认跟随点播源（浏览器模式已随浏览器移除）。
  /// 读取侧一律走 [homeSourceModeEffective]（旧存值 'browser' 回落为
  /// 跟随点播源）。
  static String get homeSourceMode =>
      _setting.get(SettingBoxKey.homeSourceMode, defaultValue: 'follow');

  static set homeSourceMode(String v) =>
      _setting.put(SettingBoxKey.homeSourceMode, v);

  /// 内置浏览器首页的起始地址（空 = 显示搜索引导页）
  static String get homeBrowserUrl =>
      _setting.get(SettingBoxKey.homeBrowserUrl, defaultValue: '');

  static set homeBrowserUrl(String v) =>
      _setting.put(SettingBoxKey.homeBrowserUrl, v);

  // ===== 恢复出厂设置（自动化 factoryreset 通道）=====
  //
  // 语义（2026-10-20 用户拍板）：「所有 UI 相关的都重置回默认出厂状态，
  // 但用户自己配置的东西尽量不删」。
  //
  // 保留（= 用户资产，不是设置）：
  //   · 接口配置本体（profiles / profileSites / sites 快照 / parses）
  //   · 手动电视地址列表 liveProfiles、本地覆盖层 livesOverrides
  //   · 弹幕接口、jx 解析器、插件市场来源、服务配置、agent 配置
  //   · 授权 key（**绝不能丢**，丢了用户要重新要码）
  //   · 收藏 / 历史 / 书架 / 下载队列（业务 box，本方法根本不碰）
  //   · 免责声明确认、匿名统计标识、WebView 凭据
  //
  // 重置（= UI 状态，恢复到默认）：
  //   · 全部外观/主题/背景/配色/密度
  //   · 底部导航开关（首页/AI/实验室回默认开，点播/电视/搜索/书架回默认关）
  //   · 自定义 tab 的 enabled 全置 false（配置保留，用户随时可再开）
  //   · 首页源模式回跟随点播源（起始网址属用户配置，保留）
  //   · 「当前启用的接口」回「不使用接口」（`__none__`）——配置都在，
  //     用户重新选一个即可（用户原话：不删地址，但自动变回不使用）
  //   · 当前选中的点播源 / 首页源 / 电视源记忆清空
  //   · 播放器/弹幕/手势/阅读器/日志等全部偏好

  /// 重置时保留的 setting box 键（用户资产白名单）：其余键全部删除回落
  /// 各自 getter 的默认值。
  static const Set<String> _factoryKeepKeys = {
    // 接口配置（点播/电视/弹幕/解析）
    SettingBoxKey.siteBackup, // 源配置快照（site box 整库镜像）
    SettingBoxKey.customLiveUrl, // 手动电视源地址（启用项，会在 site box 侧重置）
    SettingBoxKey.danmakuApiList, // 弹幕接口多配置
    SettingBoxKey.danmakuApiBase, // 弹幕当前启用接口
    SettingBoxKey.parsers, // jx 解析接口列表
    // 首页浏览器起始地址（用户自己填的网址，属用户配置）
    SettingBoxKey.homeBrowserUrl,
    // 自定义标签页配置（**条目保留、enabled 在 resetToFactory 里全置 false**）
    SettingBoxKey.customTabs,
    // 插件与服务内容
    SettingBoxKey.marketList, // 插件市场来源
    SettingBoxKey.servicesRepo, // 服务配置（drpys/T4-PHP/node 等）
    // 与源配套的凭据及一次性标记
    SettingBoxKey.webviewAuthMap, // WebView Basic Auth 凭证
    SettingBoxKey.orphanSitesCleaned, // 孤儿源清理已执行标记（重置后重跑无意义）
    SettingBoxKey.disclaimerAckVersion, // 免责条款接受状态（法律状态，非设置）
    // 匿名统计状态（非设置）：保留上报时间戳/访客标识，防恢复出厂后重复
    // 上报与 UV 虚增（与浏览器清站点数据时的 cookie 语义对齐）
    SettingBoxKey.statLastReportMs,
    SettingBoxKey.statVisitCookie,
  };

  /// 「不使用接口」的 profile id（与 SiteController.noneProfileId 同值，
  /// 由 factory_reset_test 跨实现锚点锁住）
  static const String _noneProfileId = '__none__';

  /// site box 里需要**清空**的 UI 状态键（配置本体不动）。  /// 都是「当前选择/当前记忆」，不是用户资产：
  /// - activeProfileId → 回「不使用接口」（profiles 列表还在）
  /// - homeSiteKey / lastSiteKey / lastSiteKey:tab:* → 当前源记忆
  /// - defaultLiveUrl → 接口默认电视源选择
  /// - webFullscreenDefaultKeys → Web 源默认全屏标记
  /// - disabledSiteKeys → 源停用态（重置后全部恢复启用）
  /// - prunedSitesPending → 待剪枝标记
  /// - lastSiteKey:scope:* / homeSiteKey:scope:* / siteOrder:scope:* →
  ///   按接口的选源记忆与排序（2.1.15）
  /// - incognito:scope:* → 接口眼睛无痕（2.1.18）
  static bool _isSiteUiStateKey(String k) =>
      k == 'activeProfileId' ||
      k == 'homeSiteKey' ||
      k == 'defaultLiveUrl' ||
      k == 'webFullscreenDefaultKeys' ||
      k == 'disabledSiteKeys' ||
      k == SiteBoxKey.nodeEngineSites ||
      k == 'prunedSitesPending' ||
      k == LocalCacheKey.lastSiteKey ||
      k.startsWith('lastSiteKey:tab:') ||
      k.startsWith('lastSiteKey:scope:') ||
      k.startsWith('homeSiteKey:scope:') ||
      k.startsWith('siteOrder:scope:') ||
      k.startsWith('incognito:scope:');

  /// 恢复出厂设置：UI 状态全回默认，用户配置保留。
  /// 返回清除的 setting 键数。
  static Future<int> resetToFactory() async {
    // 1) setting box：白名单外的全删（含授权以外的所有偏好）
    final doomed = [
      for (final k in _setting.toMap().keys)
        if (!_factoryKeepKeys.contains(k)) k,
    ];
    await _setting.deleteAll(doomed);

    // 2) site box：只清「当前选择/记忆」类键，配置本体（profiles/
    //    profileSites/sites/liveProfiles/livesOverrides/parses/sniffRules）
    //    一律保留
    final siteDoomed = [
      for (final k in GStorage.site.toMap().keys)
        if (_isSiteUiStateKey(k.toString())) k,
    ];
    await GStorage.site.deleteAll(siteDoomed);
    // 「不使用接口」是一个合法的 profile id（不是空串）：显式写回，
    // 否则 activeProfileId 缺失会在启动时回落 profiles.first 自动启用
    //（用户口径：自动变回「不使用任何接口」）。
    // 值必须与 SiteController.noneProfileId 一致——这里不 import 该服务
    //（storage_pref 是底层工具，避免反向依赖），由
    // test/factory_reset_test.dart 的跨实现锚点用例锁住两边一致。
    GStorage.site.put('activeProfileId', _noneProfileId);

    // 3) 自定义 tab：配置保留、**enabled 全置 false**（用户口径：不删它的，
    //    给它全部默认关了）。id/label/过滤条件原样不动，用户重新开启即可
    final tabs = Pref.customTabs;
    if (tabs.any((c) => c.enabled)) {
      Pref.customTabs = [for (final c in tabs) c.copyWith(enabled: false)];
    }

    // 4) video box 全为播放设置，一并清空
    await GStorage.video.clear();

    // 5) 搜索侧记忆回默认（搜索历史保留）
    GStorage.clearAllSearchSelections();
    GStorage.historyWord.delete(LocalCacheKey.searchOnlyDefault);
    // historyWord 备份重拍（2.1.10）：搜索历史是保留的，只 discard 会让
    // 损坏恢复丢掉搜索历史；重拍让备份反映「历史保留、勾选回默认」的当前态
    BoxBackups.historyWord.saveNow();
    GStorage.localCache.delete(LocalCacheKey.lastSiteKey);

    // 6) 清空语义闭环（G7）：作废 setting/video 的 L1 备份，防「恢复出厂 →
    //    强杀 → 重启设置复活」；video 清空后为空箱，restoreIfNeeded 不会还原
    BoxBackups.setting.discard();
    BoxBackups.video.discard();
    // site 备份要**重拍**而不是丢弃：site box 配置还在，新快照必须反映
    // 「activeProfileId=不使用接口 / 源记忆已清」的当前态，否则崩溃恢复会
    // 把旧 UI 状态搬回来
    SiteBackup.save();
    return doomed.length;
  }
}
