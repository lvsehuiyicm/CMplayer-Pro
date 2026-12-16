import 'dart:convert' show JsonEncoder, base64Decode, jsonEncode, utf8;
import 'dart:typed_data' show Uint8List;
import 'package:ds_player/utils/aes_cbc.dart';
import 'dart:io' show Directory, File, FileSystemEntity, FileSystemEntityType;
import 'dart:async' show unawaited;

import 'package:ds_player/utils/json_utils.dart';

import 'package:ds_player/http/init.dart' show T4Request;
import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/drpy3/drpy3_source_store.dart';
import 'package:ds_player/services/drpy3/drpy3_spider_client.dart';
import 'package:ds_player/services/qjs_plugin/dr2_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_source_store.dart';
import 'package:ds_player/services/web/web_source_store.dart';
import 'package:ds_player/services/t4/parse_manager.dart' show ParseManager;
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/site_trash.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:collection/collection.dart';

import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/url_normalize.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// 当前源三元组（key+api+ext）——详情/收藏/历史必须携带，换源回跳不污染当前源
class SiteTuple {
  final String key;
  final String api;
  final String ext;

  /// 源类型（py-online/qjs-online/drpy3-online/cms…，缺失回落 't4'）。
  /// 书架/收藏等离线条目重建 T4Site 时靠它走对执行通道——缺失会让 py 源
  /// 降级成 t4 走 HTTP 通道必挂（七猫书源下载全灭实锤 2026-10-10）
  final String sourceType;
  const SiteTuple({
    required this.key,
    required this.api,
    this.ext = '',
    this.sourceType = 't4',
  });

  Map<String, dynamic> toMap() => {
    'key': key,
    'api': api,
    'ext': ext,
    'sourceType': sourceType,
  };

  factory SiteTuple.fromMap(Map map) => SiteTuple(
    key: map['key']?.toString() ?? '',
    api: map['api']?.toString() ?? '',
    ext: map['ext']?.toString() ?? '',
    sourceType: map['sourceType']?.toString() ?? 't4',
  );
}

/// 多配置接口（docs/t4/SOURCE-PROFILE.md）：一份配置 URL 一个 profile，
/// 单选启用、整体切换；手动添加源不属于任何 profile，切换时保留。
class SourceProfile {
  final String id; // 'manual_<ms>' 或 url 的 md5 前 8 位
  final String name; // 默认取 url host，可改
  final String url; // 配置 JSON 地址（空 = 纯手动 profile）
  final bool enabled; // 当前启用（全局有且仅一个 true）
  final int lastRefresh; // 上次刷新时间戳（ms）

  SourceProfile({
    required this.id,
    required this.name,
    this.url = '',
    this.enabled = false,
    this.lastRefresh = 0,
  });

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'url': url,
    'enabled': enabled,
    'lastRefresh': lastRefresh,
  };

  factory SourceProfile.fromMap(Map map) => SourceProfile(
    id: map['id']?.toString() ?? '',
    name: map['name']?.toString() ?? '',
    url: map['url']?.toString() ?? '',
    enabled: map['enabled'] == true,
    lastRefresh: map['lastRefresh'] is int ? map['lastRefresh'] as int : 0,
  );

  SourceProfile copyWith({
    String? name,
    String? url,
    bool? enabled,
    int? lastRefresh,
  }) => SourceProfile(
    id: id,
    name: name ?? this.name,
    url: url ?? this.url,
    enabled: enabled ?? this.enabled,
    lastRefresh: lastRefresh ?? this.lastRefresh,
  );
}

/// 源管理 + 全局当前源（Get.put 全局单例）
class SiteController extends GetxController {
  static SiteController get to => Get.find();

  /// 合成视图：当前启用 profile 的站点 + 手动添加源（由 _rebuildSites 重建）
  final sites = <T4Site>[].obs;
  final current = Rxn<T4Site>();

  /// 首页源 key（空 = 跟随点播当前源；设置-源管理 配置，点播换源不影响首页）
  final homeSiteKey = Rxn<String>();

  /// 启动守卫本会话跳过的首页源 key（2.1.19）：BootGuard.checkStartup
  /// 发现上次启动死在该源加载中时置值，homeSite 本会话内跳过它；
  /// 仅内存、不落盘——存的键不动，下次启动恢复原首页源。误报（系统在
  /// 拉取中途杀进程）不再永久失忆。
  String? bootSkippedHomeKey;

  /// 多配置 profiles（有序，ReorderableListView 展示）
  final profiles = <SourceProfile>[].obs;
  final activeProfileId = ''.obs;

  /// 「不使用接口」哨兵 id：选中后 activeProfile 为 null，_rebuildSites
  /// 只保留手动/本地源（点播、聚合搜索等下游全部自动跟随）。
  static const noneProfileId = '__none__';

  /// 当前处于「不使用接口」模式
  bool get isNoProfileMode => activeProfileId.value == noneProfileId;

  /// 选中的导入文件夹（绝对路径；'' = 未选）。与 activeProfileId 严格单选：
  /// 选文件夹时 profile 切到 [noneProfileId]，选 profile/「不使用接口」时
  /// 清空；落 site box（'activeFolder'，与 'activeProfileId' 同款裸键），
  /// 启动恢复，文件夹不在导入列表里时回落 ''（删/移走）。
  /// Stage 7：切换列表「本地文件夹」一段 + 标题行文件夹名共用。
  final activeFolder = ''.obs;

  /// 导入文件夹列表（Pref.importedSourceFolders 的响应式镜像，供源管理页
  /// 文件夹接口卡 Obx 订阅；增删改名排序都走这里，Pref 与 Rx 双写，
  /// 启动时从 Pref 恢复）。
  final importedFolders = <String>[].obs;

  /// 单源接口卡列表（手动/本地源中不属于任何导入文件夹的源；与选中作用域
  /// 无关，供源管理页单源接口卡 Obx 订阅；_manualSites 变动时
  /// _refreshSingleSources() 重建，按 Pref.singleSourceOrder 排）。
  final singleSources = <T4Site>[].obs;

  /// 当前是否只看一个文件夹的源
  bool get isFolderMode => activeFolder.value.isNotEmpty;

  /// 全部手动/本地源注册表（key → 站点，与当前选中项无关）：
  /// _rebuildSites 的裁剪只影响内存视图 [sites]，注册表永远完整——
  /// 切换列表的文件夹个数、文件夹单选的重建都从这里取，否则切到文件夹后
  /// 再切回就丢源（快照 'sites' 只存当前视图）。启动时从持久化快照播种，
  /// 之后由 addSite/updateSite/removeSite 维护。
  final _manualSites = <String, T4Site>{};

  /// 导入文件夹显示名 = 路径最后一段（末尾斜杠先去掉；取不到时原样返回）。
  static String folderDisplayName(String folder) {
    final t = folder.endsWith('/') && folder.length > 1
        ? folder.substring(0, folder.length - 1)
        : folder;
    final i = t.lastIndexOf('/');
    return i >= 0 && i < t.length - 1 ? t.substring(i + 1) : t;
  }

  /// py-local 顶层路径探测缓存（2.1.21）：记录/内存索引都缺时才探测；
  /// 同步完成后内存索引命中，不再走探测。进程内有效即可——记录由同步
  /// 维护，探测只补首装/升级后首次启动。
  static final _pyPathProbeCache = <String, String?>{};

  /// 本地源的真实文件路径（热路径不做深扫）：
  /// py-local 三步回落——① 同步后的内存索引（最准，含子目录与三形态
  /// 归并）；② 持久化记录里的 api（2.1.21 起写入文件绝对路径；文件
  /// 移走/改名后 stale，存在性校验失败则回落第 ③ 步）；③ 顶层探测
  /// （只查内置目录 + 各导入文件夹顶层的 .so/.pyc/.py，不做深扫；
  /// 仅首装/升级后首次启动、记录尚未迁移时走，结果按 key 缓存）。
  /// 其余 -local 源（qjs/drpy3/web）的 api 本身就是文件绝对路径；
  /// 其它源返回 null（无文件夹归属）。
  static String? _localSourcePath(T4Site s) {
    if (s.key.startsWith(PySourceStore.localKeyPrefix)) {
      final resolved = PySourceStore.resolvedPathOf(s.key);
      if (resolved != null) return resolved;
      if (s.api.isNotEmpty && s.api.startsWith('/')) {
        if (File(s.api).existsSync()) return s.api;
      }
      return _probeTopLevelPyPath(s.key);
    }
    if (s.sourceType.endsWith('-local') &&
        s.api.isNotEmpty &&
        s.api.startsWith('/')) {
      return s.api;
    }
    return null;
  }

  /// py-local 顶层路径探测（2.1.21）：key → stem，按形态优先级在内置
  /// 目录与各导入文件夹顶层找文件。只做顶层 exists，不做深扫——子目录
  /// 源首启动认不出，等同步后由内存索引覆盖（次启动记录里已有路径）。
  static String? _probeTopLevelPyPath(String key) {
    if (_pyPathProbeCache.containsKey(key)) return _pyPathProbeCache[key];
    String? found;
    final stem = key.substring(PySourceStore.localKeyPrefix.length);
    final dirs = <String>[
      PySourceStore.localDirPath,
      ...Pref.importedSourceFolders,
    ];
    for (final dir in dirs) {
      for (final ext in const ['.so', '.pyc', '.py']) {
        final p = '$dir/$stem$ext';
        if (File(p).existsSync()) {
          found = p;
          break;
        }
      }
      if (found != null) break;
    }
    _pyPathProbeCache[key] = found;
    return found;
  }

  /// 本地源归属的导入文件夹（最长前缀匹配——允许嵌套导入；未命中返回 null）。
  /// 只认 [Pref.importedSourceFolders] 里的路径，内置本地目录的源不归任何
  /// 文件夹（「不使用接口」时才出现）。
  static String? folderOfSite(T4Site s) {
    final path = _localSourcePath(s);
    if (path == null) return null;
    String? best;
    for (final f in Pref.importedSourceFolders) {
      final prefix = f.endsWith('/') ? f : '$f/';
      if (path.startsWith(prefix) &&
          (best == null || f.length > best.length)) {
        best = f;
      }
    }
    return best;
  }

  /// 该源是否属于指定导入文件夹
  static bool siteInFolder(T4Site s, String folder) =>
      folderOfSite(s) == folder;

  /// 该文件夹的源个数（注册表口径，与当前选中项无关——切换列表计数用）。
  int folderSiteCount(String folder) =>
      _manualSites.values.where((s) => siteInFolder(s, folder)).length;

  /// 手动/本地源注册表 key 快照（与选中项无关、永远完整；文件夹导入报数用——
  /// 视图 [sites] 在文件夹/接口模式下是裁剪过的，按视图报数会把已入库的源
  /// 算成失败，见 folder_import.dart）。
  Set<String> get manualSiteKeys => _manualSites.keys.toSet();

  /// 源级启用/禁用（SOURCE-CHECK-DESIGN §3.2，D7）：独立键集存 site box，
  /// **不进 T4Site**——接口源被 refreshProfile 整体覆盖、合成视图
  /// _rebuildSites 重建频繁，字段化必丢；键集按 key 存天然跨刷新稳定。
  /// 落 site box 使其自动进 SiteBackup 快照（禁用态属源配置的一部分）；
  /// 独立直写点按 liveProfiles 范式同步触发 SiteBackup.save()。
  static const _disabledKeysKey = 'disabledSiteKeys';

  /// 选源作用域记忆（2.1.15）：源排序 + 上次选源按接口分别记。
  /// 作用域 key：接口 → `profile:<id>`；文件夹 → `folder:<路径>`；
  /// 「不使用接口」→ `none`。profile 改名不改 id，记忆跟随；文件夹
  /// 改名（路径变）记忆不跟随——路径是文件夹的唯一身份。
  static const _siteOrderPrefix = 'siteOrder:scope:';
  static const _lastSiteScopePrefix = 'lastSiteKey:scope:';
  static const _homeSiteScopePrefix = 'homeSiteKey:scope:';

  /// 无痕眼睛（2.1.18）：按作用域存的接口眼睛。`incognito:scope:<作用域>` = true
  /// → 闭眼，该接口全无痕（看片不写历史）；缺 key = 睁眼，正常记历史。
  /// 只有接口行有眼睛（文件夹/「不使用接口」没有），所以实际只会存
  /// `profile:<id>` 的键；profile 改名不改 id，眼睛状态跟随。
  static const _incognitoPrefix = 'incognito:scope:';

  /// 禁用 key 集（内存 Rx：源管理页灰显/检测页批量操作响应式刷新）
  final disabledKeys = <String>{}.obs;

  /// 从 site box 读禁用集（onInit 装载 + 单测直入共用）
  Set<String> readDisabledKeysFromBox() =>
      (GStorage.site.get(_disabledKeysKey) as List?)
          ?.whereType<String>()
          .toSet() ??
      const {};

  bool isSiteDisabled(String key) => disabledKeys.contains(key);

  /// 用户可选源 = 全量 sites − 禁用集（§五消费点矩阵统一口径：
  /// 换源/首页/搜索/自定义 tab 全走它；源管理页与检测页不过滤）
  List<T4Site> get activeSites =>
      sites.whereNot((s) => disabledKeys.contains(s.key)).toList();

  void disableSites(Iterable<String> keys) => _setDisabledKeys(keys, true);

  void enableSites(Iterable<String> keys) => _setDisabledKeys(keys, false);

  void _setDisabledKeys(Iterable<String> keys, bool disabled) {
    final changed = keys
        .where(
          (k) =>
              k.isNotEmpty &&
              (disabled ? !disabledKeys.contains(k) : disabledKeys.contains(k)),
        )
        .toList();
    if (changed.isEmpty) return;
    disabled ? disabledKeys.addAll(changed) : disabledKeys.removeAll(changed);
    disabledKeys.refresh();
    _persistDisabledKeys();
    Audit.log(
      disabled ? 'site.disable' : 'site.enable',
      after: {'count': '${changed.length}'},
    );
    // 首页源被禁用 → 回落跟随点播（§3.2 回落集扩 activeSites；
    // _rebuildSites 校正是启动链兜底，这里是运行期即时回落）
    if (disabled && disabledKeys.contains(homeSiteKey.value)) {
      setHomeSiteKey(null);
    }
  }

  void _persistDisabledKeys() {
    GStorage.site.put(_disabledKeysKey, disabledKeys.toList());
    // 禁用状态属源配置的一部分：独立直写点同步快照（§3.2）
    SiteBackup.save();
  }

  /// Web 源「默认全屏打开」key 集（2026-10-19）：**不进 T4Site**——理由
  /// 同 disabledKeys（接口源 refreshProfile 整体覆盖字段、合成视图频繁
  /// 重建）；按 key 存天然跨刷新稳定，且落 site box 自动进 SiteBackup。
  /// 仅对 isWeb 源有语义（WebPane 挂载时读取），非 Web 源即便误入集也不生效。
  static const _webFullscreenKeysKey = 'webFullscreenDefaultKeys';

  /// 默认全屏的 Web 源 key 集（Rx：菜单开关/源管理徽标响应式）
  final webFullscreenKeys = <String>{}.obs;

  /// 从 site box 读（onInit 装载 + 单测直入共用）
  Set<String> readWebFullscreenKeysFromBox() =>
      (GStorage.site.get(_webFullscreenKeysKey) as List?)
          ?.whereType<String>()
          .toSet() ??
      const {};

  /// 该源是否「切过去就自动全屏」
  bool isWebFullscreenDefault(String key) => webFullscreenKeys.contains(key);

  /// 设置/取消某源的默认全屏。返回值 = 是否真的发生了变更（幂等）
  bool setWebFullscreenDefault(String key, bool on) {
    if (key.isEmpty) return false;
    if (on == webFullscreenKeys.contains(key)) return false;
    on ? webFullscreenKeys.add(key) : webFullscreenKeys.remove(key);
    webFullscreenKeys.refresh();
    GStorage.site.put(_webFullscreenKeysKey, webFullscreenKeys.toList());
    SiteBackup.save(); // 独立直写点同步快照（同 disabledKeys 范式）
    Audit.log('site.web_fullscreen', after: {'key': key, 'on': '$on'});
    return true;
  }

  // 旧版配置 URL 列表（迁移后清空，保留字段兼容旧数据读取）
  final configUrls = <String>[].obs;

  @override
  void onInit() {
    super.onInit();
    homeSiteKey.value = GStorage.site.get('homeSiteKey')?.toString();
    if ((homeSiteKey.value ?? '').isEmpty) homeSiteKey.value = null;
    _restoreFromBackupIfNeeded();
    disabledKeys.addAll(readDisabledKeysFromBox());
    webFullscreenKeys.addAll(readWebFullscreenKeysFromBox());
    _loadFromDb();
    // 启动时后台静默刷新当前 profile（不阻塞 UI，失败静默）
    // 错峰（PERF B2-4）：网络拉取 + 三重 JSON 往返是首帧后最重的活，
    // 延迟 1.5s 避开首屏图片解码高峰（冷启动后 1-2s 滑动掉帧的主源）
    Future<void>.delayed(
      const Duration(milliseconds: 1500),
      silentRefreshActive,
    );
    // sdcard 五路本地源扫描入库（py 未授权/非 Android 静默跳过，§6.5；
    // qjs QJS-PLUGIN-DESIGN §6.2；dr2 DR2-OPT-DESIGN W10；dr3 APK接入指南
    // §5.3；web WEB-SOURCE-DESIGN §3.2）。批量窗口（PERF B2 余项）：
    // N 条增量落盘合并为 1 次
    Future<void>.microtask(
      () => suspendPersistDuring(
        () => Future.wait([
          syncPyLocalSources(),
          syncQjsLocalSources(),
          syncDr2LocalSources(),
          syncDrpy3LocalSources(),
          syncWebLocalSources(),
        ]),
      ),
    );
    // 回收站 30 天超期清理（SOURCE-CHECK-DESIGN §3.3；静默，失败无感）
    Future<void>.microtask(SiteTrash.cleanupExpired);
  }

  /// 本地源失效清理（2026-09-19 todo4#3 用户拍板）：扫描完成后，sdcard 上
  /// 文件已删除的本地源条目移除——「明知道源不存在但换源弹层还能选」
  /// 不可接受。G4 两道闸（BACKUP-RESTORE-DESIGN §四，防 sdcard/USB 未挂载
  /// 误删全部本地源）：①扫描根目录不存在 → 视为「不可判定」跳过剪枝；
  /// ②真剪枝延迟一次会话——本轮只写 `prunedSitesPending` 标记 + 日志，
  /// 下次启动确认仍缺才删；用户把文件放回去（重插 USB 等）或源管理
  /// 「保留」即自动/手动解除标记。homeSiteKey 指向被清源时一并清除。
  /// public + 全参数化 = 单测三分支直入（test/backup_service_test.dart）。
  static const _prunedPendingKey = 'prunedSitesPending';

  /// 当前待删除标记（源管理横幅用）
  Set<String> get prunedSitesPending =>
      (GStorage.site.get(_prunedPendingKey) as List?)
          ?.whereType<String>()
          .toSet() ??
      const {};

  /// 用户主动保留：清除全部待删除标记（源管理横幅「全部保留」）
  void retainPendingPrunedSites() {
    GStorage.site.delete(_prunedPendingKey);
  }

  /// 清除单个 key 的剪枝待删标记（R5 恢复×剪枝对齐：回收站恢复即「用户
  /// 明确要这个源」，给足宽限；勿全清其他 key）
  void clearPrunedPending(String key) {
    final pending = prunedSitesPending;
    if (!pending.contains(key)) return;
    final next = {...pending}..remove(key);
    if (next.isEmpty) {
      GStorage.site.delete(_prunedPendingKey);
    } else {
      GStorage.site.put(_prunedPendingKey, next.toList());
    }
  }

  // ignore: avoid_catches_without_on_clauses
  void pruneMissingLocalSites({
    required bool Function(T4Site) isLocalOf,
    required bool Function(String key) isKeyOf,
    required Set<String> scannedKeys,
    required String tag,
    required Directory scanRoot,
  }) {
    // 闸一：扫描根目录不存在（sdcard/USB 未挂载）→ 跳过（非用户删除）
    try {
      if (!scanRoot.existsSync()) return;
    } catch (_) {
      return; // stat 失败同样视为不可判定
    }
    final staleKeys = sites
        .where((s) => isLocalOf(s) && !scannedKeys.contains(s.key))
        .map((s) => s.key)
        .toSet();
    final pending = prunedSitesPending;
    if (staleKeys.isEmpty && pending.isEmpty) return;
    // 上轮已标记且本轮确认仍缺 → 真删
    final toDelete = staleKeys.where(pending.contains).toList();
    // 闸二写回：仍缺失且未删的 + 其他路的标记（pending 四路共用一个键，
    // 本路域内已恢复/已删的自然移除，其他路的不动）
    final nextPending = {
      for (final k in staleKeys)
        if (!toDelete.contains(k)) k,
      for (final k in pending)
        if (!isKeyOf(k)) k,
    };
    if (nextPending.isEmpty) {
      GStorage.site.delete(_prunedPendingKey);
    } else {
      GStorage.site.put(_prunedPendingKey, nextPending.toList());
    }
    final newlyMarked = staleKeys.where((k) => !pending.contains(k)).toList();
    if (newlyMarked.isNotEmpty) {
      debugPrint(
        '[$tag] ${newlyMarked.length} local sites missing, '
        'marked pending prune (next launch confirms): $newlyMarked',
      );
    }
    for (final key in toDelete) {
      debugPrint('[$tag] prune missing local site: $key');
      removeSite(key);
      if (homeSiteKey.value == key) homeSiteKey.value = null;
    }
  }

  /// 扫描本地 QJS 源目录（spider/js/，Android sdcard / 桌面 appSupport
  /// 同构——PC-PLUGIN-DESIGN §4.7），新文件直接入库（名称=文件名带 (JS)
  /// 后缀）；文件变化按 mtime+size 刷新 api（worker 每次原样读盘，
  /// 无需 sha 缓存）；目录上被删文件对应条目自动清理（2026-09-19 todo4#3）。
  Future<void> syncQjsLocalSources() async {
    try {
      // scanRoot 先取并兜失效回落（path_provider 不可用的测试环境不再
      // 打 sync failed 噪音日志；不存在目录 → prune 跳过）
      final scanRoot = await QjsSourceStore.localDir().catchError(
        (_) => Directory('cmplayer_local_unavailable'),
      );
      // 导入文件夹被删/移走时扫描跳过并记一条（不阻塞同步）
      for (final folder in Pref.importedSourceFolders) {
        if (!Directory(folder).existsSync()) {
          debugPrint('[qjs_local] imported folder missing, skipped: $folder');
        }
      }
      // 内置目录 + 导入文件夹列表一起扫（直接读原文件夹，不复制）
      final scanned = QjsSourceStore.scanLocalSitesIn([
        scanRoot.path,
        ...Pref.importedSourceFolders,
      ]);
      pruneMissingLocalSites(
        isLocalOf: (s) => QjsSourceStore.isLocalKey(s.key),
        isKeyOf: QjsSourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'qjs_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[qjs_local] scanned ${scanned.length}');
      // 收录链×回收站互斥（R1-B 目录即名单）：在回收站中的源跳过收录，
      // 恢复即出站自动放行
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          // 文件路径/名变了（同 key：文件名即 key）：刷新 api/name，保留用户 ext
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[qjs_local] sync failed: $e');
    }
  }

  /// 扫描本地 dr2 规则源目录（spider/dr2/，Android sdcard / 桌面 appSupport
  /// 同构——PC-PLUGIN-DESIGN §4.7；docs/plugin/DR2-OPT-DESIGN.md W10），
  /// 新文件直接入库（名称带 (dr2) 后缀；api=内置 drpy2 引擎哨兵 +
  /// ext=file://规则文件，由 drpy2 引擎装配）；被删文件对应条目
  /// 自动清理（2026-09-19 todo4#3）。
  Future<void> syncDr2LocalSources() async {
    try {
      final scanRoot = await Dr2SourceStore.localDir().catchError(
        (_) => Directory('cmplayer_local_unavailable'),
      );
      final scanned = await Dr2SourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => Dr2SourceStore.isLocalKey(s.key),
        isKeyOf: Dr2SourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'dr2_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[dr2_local] scanned ${scanned.length}');
      // 收录链×回收站互斥（R1-B，同 qjs 路）
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          // 装配规则变了（同 key：文件名即 key）：刷新 api/name，保留用户 ext
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[dr2_local] sync failed: $e');
    }
  }

  /// 扫描本地 drpy3 源目录（spider/dr3/，Android sdcard / 桌面 appSupport
  /// 同构——PC-PLUGIN-DESIGN §4.7），新文件直接入库（名称=文件名
  /// 带 (DR3) 后缀，2026-09-19 todo4#8 由 (D3) 统一）；drpy2 老源特征过滤
  /// （fjs 不支持，Drpy3SourceStore）；文件变化按内容刷新装载（首次调用时
  /// 重读文件 loadSource）；删除文件对应条目自动清理（2026-09-19 todo4#3）。
  Future<void> syncDrpy3LocalSources() async {
    try {
      final scanRoot = await Drpy3SourceStore.localDir().catchError(
        (_) => Directory('cmplayer_local_unavailable'),
      );
      final scanned = await Drpy3SourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => Drpy3SourceStore.isLocalKey(s.key),
        isKeyOf: Drpy3SourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'drpy3_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[drpy3_local] scanned ${scanned.length}');
      // 源热更（2026-09-28）：sync 即「磁盘真相可能已变」——无条件失效
      // 引擎内装载缓存，下次调用重读文件 loadSource（同 key 替换实例 =
      // 热更路径）。此前 Drpy3SpiderClient.invalidate 零调用，本地源文件
      // 修改（含 agent write_source）必须重启 app 才生效
      for (final site in scanned) {
        unawaited(Drpy3SpiderClient.invalidate(site.key));
      }
      // 收录链×回收站互斥（R1-B，同 qjs 路）
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[drpy3_local] sync failed: $e');
    }
  }

  /// 扫描本地 Web 源目录（spider/html/，Android sdcard / 桌面 appSupport
  /// 同构——docs/web/WEB-SOURCE-DESIGN.md §3.2）：单 html 文件与含
  /// index.html 的目录包各注册一源（名称带 (WEB) 后缀）；文件删除对应
  /// 条目自动清理（pruneMissingLocalSites 软删回收站语义，同四路本地源）。
  Future<void> syncWebLocalSources() async {
    try {
      // 授权通过即建目录（py 同款）：app 身份 mkdir 规避 adb/root 预建
      // 目录在部分 FUSE（雷电 Android 9 实锤）对 app 呈现 other 无 r 位
      // → listSync errno 13 的扫描失败
      await WebSourceStore.ensureLocalDir();
      final scanRoot = await WebSourceStore.localDir().catchError(
        (_) => Directory('cmplayer_local_unavailable'),
      );
      final scanned = await WebSourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => WebSourceStore.isLocalKey(s.key),
        isKeyOf: WebSourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'web_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[web_local] scanned ${scanned.length}');
      // 收录链×回收站互斥（R1-B，同 qjs 路）
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[web_local] sync failed: $e');
    }
  }

  /// 扫描 sdcard 本地源目录，未入库文件以文件头 @header 元数据入库。
  /// 已入库条目以**文件内容 sha** 判定是否刷新：文件变化（或从未应用过头
  /// 元数据的存量）→ 重读头声明覆盖 name/三开关/类型/图标（ext 保留用户值）；
  /// 文件未变 → 完全不动（用户在管理页的批量设置/编辑得以保留）。
  /// sdcard 上被删文件对应条目自动清理（2026-09-19 todo4#3，授权通过才判定，
  /// 无权限时文件系统不可读不动条目）。
  /// PC 已随 python-win worker 放开（PC-PY-EXEC-DESIGN §5.5-2）：本地目录
  /// 走 `<appSupport>/sdcard/cmplayer pro/spider/hipy` 桌面模拟根，.so 形态由
  /// scanLocalSources 平台跳过（架构不兼容永不可执行）。
  /// 进行中的 py 同步（并发合并：页面刷新/启动扫描/调试钩子同时触发只跑一次）
  Future<void>? _pySyncInflight;
  static DateTime? _pyLastSyncAt;

  /// 15s 内的重复扫描直接复用（启动扫描刚跑过时打开管理页不再重扫）。
  /// 手动刷新/导入/外部文件变化后必须传 force=true。
  Future<void> syncPyLocalSources({bool force = false, bool? storageGranted}) {
    final existing = _pySyncInflight;
    if (existing != null) {
      if (!force) return existing;
      // force：等在途同步跑完再重扫——在途同步的扫描列表在它开始时读取，
      // 不含刚持久化的新文件夹；直接复用它会让新导的源进不了注册表
      //（2.1.1 导入 130 个报失败实锤）。非 force 仍复用在途结果。
      return existing.then(
        (_) => syncPyLocalSources(force: true, storageGranted: storageGranted),
      );
    }
    final last = _pyLastSyncAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 15)) {
      return Future<void>.value();
    }
    return _pySyncInflight =
        _doSyncPyLocalSources(storageGranted: storageGranted).whenComplete(() {
      _pySyncInflight = null;
    });
  }

  Future<void> _doSyncPyLocalSources({bool? storageGranted}) async {
    // 打开 py 源管理页的耗时归因锚点（[py_local] sync done ...）：
    // scan=后台 isolate 扫描/哈希，total=含主线程落库的真实墙钟
    final sw = Stopwatch()..start();
    var scanMs = 0;
    try {
      final granted =
          storageGranted ?? await PyPluginManager.hasStoragePermission();
      debugPrint('[py_local] storage granted=$granted');
      if (!granted) return;
      // 授权通过即建目录：用户马上可以把 py 文件放进 sdcard
      PySourceStore.ensureLocalDir();
      // 导入文件夹被删/移走时扫描跳过并记一条（不阻塞同步）
      for (final folder in Pref.importedSourceFolders) {
        if (!Directory(folder).existsSync()) {
          debugPrint('[py_local] imported folder missing, skipped: $folder');
        }
      }
      // 扫描 + 读取 + sha256 + 文件头解析全在后台 isolate：73 个源约 3MB，
      // 主 isolate 逐文件 readAsBytesSync+sha256 是打开管理页卡顿的主源
      // 内置目录 + 导入文件夹列表一起扫（直接读原文件夹，不复制）
      final t0 = sw.elapsedMilliseconds;
      final scanned = await PySourceStore.scanLocalSourcesParsedIn([
        PySourceStore.localDirPath,
        ...Pref.importedSourceFolders,
      ]);
      scanMs = sw.elapsedMilliseconds - t0;
      debugPrint('[py_local] scanned ${scanned.length} in ${scanMs}ms');
      // key 规则 = local_py_<文件名去源后缀>（siteFromLocalFile 同款）
      String keyOf(PyScannedSource s) => '${PySourceStore.localKeyPrefix}${s.stem}';

      PySourceStore.setResolvedPaths({
        for (final s in scanned) keyOf(s): s.path,
      });

      // 批量落盘窗口：addSite/updateSite/prune 逐条触发的三份快照全链
      //（site box + setting 快照 + JSON 备份）合并成窗口关闭后的一次。
      // 首装 73 个本地源时这是打开管理页卡顿的第二个主源。
      await suspendPersistDuring(() async {
        pruneMissingLocalSites(
          isLocalOf: (s) => s.key.startsWith(PySourceStore.localKeyPrefix),
          isKeyOf: (k) => k.startsWith(PySourceStore.localKeyPrefix),
          scannedKeys: scanned.map(keyOf).toSet(),
          tag: 'py_local',
          scanRoot: Directory(PySourceStore.localDirPath),
        );
        // 收录链×回收站互斥（R1-B，同四路本地源）
        final trashed = await SiteTrash.trashedSafeKeys();
        final appliedShas = PySourceStore.appliedShaSnapshot();
        final toMark = <String, String>{};
        for (final s in scanned) {
          final site = T4Site.fromDbMap(s.site);
          if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
          final existing = sites.firstWhereOrNull((e) => e.key == site.key);
          final applied = appliedShas[site.key];
          // 名称规则迁移：旧实现曾用 @header.title 命名本地源（丢文件名的
          // [书] 等成分，七猫实锤）——迁移为文件名规则命名
          final titleLegacy = s.headerTitle.isNotEmpty &&
              existing != null &&
              existing.name ==
                  '${s.headerTitle}${PySourceStore.displayNameSuffix}';
          if (existing == null) {
            addSite(site);
            toMark[site.key] = s.sha;
          } else if (applied == s.sha && !titleLegacy) {
            // 文件未变且名称符合现行规则：不动名称与用户设置。
            // 例外——路径迁移：旧记录 api 为空（2.1.21）、或文件夹改名/移走
            // 后 api 变了（2.2.3），扫描已知新路径时只补 api（qjs 同款）；
            // 启动首遍 _rebuildSites 靠记录里的路径认文件夹，不补则旧源
            // 永远走不到第二步回落（顶层探测只补首启动），改名后冷启动也
            // 会断在旧路径上。
            if (site.api.isNotEmpty && existing.api != site.api) {
              updateSite(_withApi(existing, site.api));
            }
          } else {
            // 文件变化 / 从未应用 / title 旧规则名称迁移：按头+文件名刷新。
            // api 取新扫描到的路径（2.1.21）：此前取 existing.api，旧记录
            // api 恒空，文件一变路径迁移就断在这里。
            updateSite(
              T4Site(
                key: existing.key,
                name: site.name,
                api: site.api,
                ext: existing.ext,
                searchable: site.searchable,
                quickSearch: site.quickSearch,
                filterable: site.filterable,
                icon: site.icon,
                category: site.category,
                fromProfile: existing.fromProfile,
                sourceType: existing.sourceType,
              ),
            );
            toMark[site.key] = s.sha;
          }
        }
        // 批量落库（N 次 Hive 写 → 1 次）
        PySourceStore.markAppliedShas(toMark);
      });
      _pyLastSyncAt = DateTime.now();
      debugPrint('[py_local] sync done: scan=${scanMs}ms '
          'total=${sw.elapsedMilliseconds}ms');
    } catch (e) {
      debugPrint('[py_local] sync failed: $e');
    }
  }

  // ============ 存取 ============

  String _profileSitesKey(String id) => 'profileSites:$id';

  List<T4Site> _loadProfileSites(String id) {
    final raw = GStorage.site.get(_profileSitesKey(id));
    if (raw is List) {
      // 接口源改名覆盖表（2.1.7）：改名只记覆盖表，配置文件本身不动，
      // 这里加载时套用——刷新重载配置也不会丢改名。
      final overrides = _siteNameOverrides();
      return raw.map((e) {
        final s = T4Site.fromDbMap(Map<String, dynamic>.from(e as Map));
        final renamed = overrides[s.key];
        if (renamed != null) s.name = renamed;
        return s;
      }).toList();
    }
    return [];
  }

  /// 接口源改名覆盖表（`Map<key, 显示名>`，FongMi site_names 同款）
  Map<String, String> _siteNameOverrides() {
    final raw = GStorage.site.get(SiteBoxKey.siteNameOverrides) as Map? ?? {};
    return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  void _saveSiteNameOverrides(Map<String, String> overrides) {
    GStorage.site.put(SiteBoxKey.siteNameOverrides, overrides);
  }

  /// 回收站恢复接口源 → 回写活跃 profile 的持久层（R1-B 补链，2026-10-15
  /// 评审精修）：refreshProfile 的回收站过滤是覆盖式落盘，恢复后
  /// profileSites 缺此源；而 `_rebuildSites` 的快照播种只认手动/本地源
  /// 前缀——不回写则「恢复 + 离线重启」即丢（在线要等 1.5s 静默刷新拉回）。
  /// 手动/本地源不走 profile（各回各的收录链），无活跃 profile 不写。
  void appendProfileSiteOnRestore(T4Site s) {
    if (isManualOrLocalSite(s)) return;
    final id = activeProfileId.value;
    if (id.isEmpty || id == noneProfileId) return;
    final list = _loadProfileSites(id);
    if (list.any((e) => e.key == s.key)) return;
    _saveProfileSites(id, [...list, s]);
  }

  /// 持久化的合成站点快照（含手动源；fromProfile 为空的即手动源）
  List<T4Site> _loadPersistedSites() {
    final raw = GStorage.site.get('sites');
    if (raw is List) {
      return raw
          .map((e) => T4Site.fromDbMap(Map<String, dynamic>.from(e as Map)))
          .toList();
    }
    return const [];
  }

  void _saveProfileSites(String id, List<T4Site> list) {
    GStorage.site.put(
      _profileSitesKey(id),
      list.map((s) => s.toDbMap()).toList(),
    );
  }

  /// site box 整库快照 → setting box + 独立 JSON 文件（SiteBackup）。
  /// hive_ce 对写坏的自恢复 = 清空该 box，源配置会整箱丢失；
  /// 每次持久化后拍快照，启动时发现 site box 空了就还原。
  /// JSON 链（SiteBackup）额外覆盖电视地址等非 sites 键，且写法原子不惧崩溃。
  void _backupSiteConfig() {
    GStorage.setting.put(SettingBoxKey.siteBackup, GStorage.site.toMap());
    SiteBackup.save();
  }

  void _restoreFromBackupIfNeeded() {
    if (GStorage.site.isNotEmpty) return;
    // 链一：独立 JSON（原子写，覆盖全键，优先）
    final jsonBackup = SiteBackup.load();
    if (jsonBackup != null) {
      GStorage.site.putAll(jsonBackup.site);
      final live = GStorage.setting.get(SettingBoxKey.customLiveUrl);
      if ((live == null || live.toString().isEmpty) &&
          jsonBackup.customLiveUrl.isNotEmpty) {
        GStorage.setting.put(
          SettingBoxKey.customLiveUrl,
          jsonBackup.customLiveUrl,
        );
      }
      // ignore: avoid_print
      print('[site] site box 为空，已从 JSON 备份恢复 ${jsonBackup.site.length} 项配置');
      // 数据恢复路径必须留痕（设计 §3.5 site.restore：最该审计的地方曾是裸 print）
      Audit.log(
        'site.restore',
        after: {'count': '${jsonBackup.site.length}', 'from': 'json'},
      );
      return;
    }
    // 链二：setting-box 快照（历史遗留链，保留兜底）
    final snap = GStorage.setting.get(SettingBoxKey.siteBackup);
    if (snap is! Map || snap.isEmpty) return;
    GStorage.site.putAll(Map<String, dynamic>.from(snap));
    // ignore: avoid_print
    print('[site] site box 为空，已从备份恢复 ${snap.length} 项配置');
    Audit.log(
      'site.restore',
      after: {'count': '${snap.length}', 'from': 'snapshot'},
    );
  }

  /// 备份恢复后的重载入口（BACKUP-RESTORE §5.5 分发重载）：
  /// 全量重建 profiles/sites（恢复覆盖 site box 后 UI 同步）
  void reloadFromBox() => _loadFromDb();

  void _loadFromDb() {
    // profiles
    final rawProfiles = GStorage.site.get('profiles');
    if (rawProfiles is List) {
      profiles.value = rawProfiles
          .map(
            (e) => SourceProfile.fromMap(Map<String, dynamic>.from(e as Map)),
          )
          .toList();
    }
    activeProfileId.value =
        GStorage.site.get('activeProfileId')?.toString() ?? '';
    // 选中的导入文件夹：不在导入列表里（删/移走）回落 ''（= 未选）。
    final savedFolder = GStorage.site.get(SiteBoxKey.activeFolder)?.toString() ?? '';
    activeFolder.value =
        savedFolder.isNotEmpty && Pref.importedSourceFolders.contains(savedFolder)
            ? savedFolder
            : '';
    // 导入文件夹响应式镜像（文件夹接口卡订阅；之后增删改名排序都双写）。
    importedFolders.assignAll(Pref.importedSourceFolders);

    // 旧 configUrls 非空 → 迁移为 profiles（异步，不阻塞 UI）
    final urls = GStorage.site.get('configUrls');
    if (urls is List) {
      configUrls.value = urls.whereType<String>().toList();
    }
    if (configUrls.isNotEmpty && profiles.isEmpty) {
      _migrateConfigUrls();
    }

    _cleanupOrphanOnlineSites();
    // 手动源注册表播种（启动首帧 _rebuildSites 的裁剪依据；只认手动/本地源，
    // 与 _rebuildSites 旧播种同口径）。
    for (final s in _loadPersistedSites()) {
      if (isManualOrLocalSite(s)) _manualSites[s.key] = s;
    }
    _rebuildSites();
    _refreshSingleSources();
  }

  /// 孤儿在线源一次性清理（2026-09-17 源叠加治理存量面）：持久化合成快照
  /// 里的接口配置源（非手动/本地）视为旧接口残留，启动清除一次。播种过滤
  /// 已在 _rebuildSites 堵住增量，这里只清存量快照，防止「我的」页/选源
  /// 计数虚高。dr2local 等本地源由 isManualOrLocalSite 白名单保留。
  void _cleanupOrphanOnlineSites() {
    final flag = GStorage.setting.get(
      SettingBoxKey.orphanSitesCleaned,
      defaultValue: false,
    );
    if (flag == true) return;
    final persisted = _loadPersistedSites();
    final kept = persisted.where(isManualOrLocalSite).toList();
    final removed = persisted.length - kept.length;
    GStorage.site.put('sites', kept.map((s) => s.toDbMap()).toList());
    GStorage.setting.put(SettingBoxKey.orphanSitesCleaned, true);
    if (removed > 0) {
      debugPrint('[site] 孤儿在线源清理：移除 $removed 个旧接口残留');
      Audit.log('site.orphanCleanup', after: {'removed': '$removed'});
    }
    _backupSiteConfig();
  }

  void _persistProfiles() {
    GStorage.site.put(
      'profiles',
      profiles.map((p) => p.toMap()).toList(),
    );
    GStorage.site.put('activeProfileId', activeProfileId.value);
    GStorage.site.put(SiteBoxKey.activeFolder, activeFolder.value);
    _backupSiteConfig();
  }

  /// 手动/本地源判定（合成视图播种与孤儿清理共用，2026-09-17 源叠加治理）：
  /// manual_ 前缀=手动添加单源；*-local 类型或各类本地扫描 key 前缀=本地
  /// 自动源。接口配置源不满足任何一条——旧版把接口源直接并进合成视图且
  /// T4Site.fromProfile 恒空，播种过滤形同虚设，快照里的接口源切/删接口
  /// 都清不掉（用户实测的「源叠加」根因），一律不再按手动源播种。
  static bool isManualOrLocalSite(T4Site s) =>
      s.key.startsWith('manual_') ||
      s.key.startsWith('dr2local_') ||
      s.key.startsWith('local_js_') ||
      s.key.startsWith('local_py_') ||
      s.key.startsWith('local_drpy3_') ||
      s.key.startsWith('local_web_') ||
      s.sourceType.endsWith('-local');

  /// 在线接口判定（2.1.34）：配置 URL 是 http/https 的 profile；
  /// file:// 本地配置与空地址 profile 不算在线。
  static bool isOnlineProfile(SourceProfile p) =>
      p.url.startsWith('http://') || p.url.startsWith('https://');

  /// sites = 当前选中项的源（Stage 7 严格单选，三选一）：
  /// 文件夹 → 仅该文件夹的源；profile → 仅该 profile 的站点；
  /// 「不使用接口」→ 全部手动/本地源。手动源不再混进接口里。
  /// 接口站点可用性过滤（2.2.13 抽出供 profileSites 与 _rebuildSites 共用；
  /// 自愈过滤：旧持久化数据里 type=3 全量收录期的 py-online 条目可能 api 为
  /// .js（drpy2/catvod，非 py 脚本）——过滤防止误走 py 链路；qjs-online
  /// 对称校验 api 必须含 .js）。
  static bool isUsableProfileSite(T4Site s) =>
      (s.sourceType != 'py-online' || s.api.contains('.py')) &&
      (s.sourceType != 'qjs-online' || s.api.contains('.js'));

  /// 某接口的全部站点（2.2.13：检测全量范围用；与 _rebuildSites 同口径：
  /// 改名覆盖表 + py/qjs-online api 过滤）。
  List<T4Site> profileSites(String id) =>
      _loadProfileSites(id).where(isUsableProfileSite).toList();

  /// 全部手动/本地源注册表（与选中项无关、永远完整；2.2.13：检测全量范围用）。
  Iterable<T4Site> get allManualSites => _manualSites.values;

  /// 手动源取注册表 [_manualSites]（与选中项无关、永远完整），
  /// 不再从内存视图/快照播种（视图在文件夹模式下是裁剪过的）。
  void _rebuildSites() {
    final merged = <T4Site>[];
    // 提升到函数顶层：applyProfileParses（函数末尾）也要用 active，
    // 基线就是这么声明的；Stage 7 改写时误把它收进了 else 分支导致编译失败。
    final active = activeProfile;
    if (isFolderMode) {
      // 仅该文件夹的源（注册表口径；路径未解析出的 py 源暂不归属，
      // 启动同步完成后 addSite 补入——见 addSite）。
      for (final s in _manualSites.values) {
        if (siteInFolder(s, activeFolder.value)) merged.add(s);
      }
    } else {
      if (active != null) {
        // 仅该 profile 的站点（Stage 7 严格单选：手动源不混入接口；
        // 可用性过滤见 isUsableProfileSite）
        merged.addAll(profileSites(active.id));
      } else {
        // 「不使用接口」：全部手动/本地源
        merged.addAll(_manualSites.values);
      }
    }
    sites.value = merged;
    // 用户拖动排序（2.1.15）：按本接口存的顺序排，未知 key（新源/刷新
    // 回灌）追加末尾、保持原相对顺序；无存序时不动。
    _applySiteOrder();
    // current 校正：先按本接口记忆（2.1.15），再按旧全局 lastSiteKey
    // 兼容（升级前唯一记忆），最后取首个未禁用源（回落集 = activeSites，
    // §3.2）。切接口不再丢上次选的源：全局键会被另一接口的选源覆盖，
    // 本接口记忆只认本接口。
    final scopeLastKey =
        GStorage.site.get('$_lastSiteScopePrefix$_siteScopeKey');
    final curKey =
        scopeLastKey ?? GStorage.site.get(LocalCacheKey.lastSiteKey);
    current.value = sites.firstWhereOrNull(
      (s) => s.key == curKey && !isSiteDisabled(s.key),
    );
    current.value ??= sites.firstWhereOrNull((s) => !isSiteDisabled(s.key));
    current.value ??= sites.firstOrNull;
    // 首页源按本接口恢复（2.1.15）：先读本接口记忆；没有则用旧全局键
    // 兼容（升级前唯一记忆，若属于本接口则收编成本接口记忆）；都不命中
    // → 跟随点播（homeSiteKey 空）。旧行为「切到新接口发现 key 不在
    // 就删全局键」会把原接口的首页源记忆一起丢掉，本版不再删——各接口
    // 记忆分键存、互不干扰；禁用集并入判定（§3.2 回落集扩 activeSites）。
    final scopeHomeKey = '$_homeSiteScopePrefix$_siteScopeKey';
    final rememberedHome = GStorage.site.get(scopeHomeKey)?.toString();
    final legacyHome = GStorage.site.get('homeSiteKey')?.toString();
    String? hk;
    if (rememberedHome != null &&
        rememberedHome.isNotEmpty &&
        merged.any((s) => s.key == rememberedHome) &&
        !disabledKeys.contains(rememberedHome)) {
      hk = rememberedHome;
    } else if (legacyHome != null &&
        legacyHome.isNotEmpty &&
        merged.any((s) => s.key == legacyHome) &&
        !disabledKeys.contains(legacyHome)) {
      hk = legacyHome;
      // 收编：旧全局记忆属于本接口，写成本接口记忆
      GStorage.site.put(scopeHomeKey, hk);
    }
    homeSiteKey.value = hk;
    // 全局键保留为当前作用域的镜像（兼容旧读取口径）
    if (hk == null) {
      GStorage.site.delete('homeSiteKey');
    } else {
      GStorage.site.put('homeSiteKey', hk);
    }
    // 源配置解析器随 active profile 同步注入（docs/t4/PARSE-MANAGE-DESIGN.md §2.4；
    // 启动首帧 ParseManager 尚未注册，ParseManager.onInit 自行播种）
    if (Get.isRegistered<ParseManager>()) {
      ParseManager.to.applyProfileParses(active?.id ?? '');
    }
    // 电视 lives 随 active profile 同步注入（2.2.30：此前 lives 只存全局键、
    // 切接口不换 lives，本地包的直播源切过去也显示不出来——电视源为空）
    applyProfileLives(active?.id ?? '');
    _persistSites();
  }

  void _persistSites() {
    // 批量扫描窗口内只攒不写（PERF B2 余项 N→1）：首装几十个本地源时
    // addSite 逐条触发的落盘合并为窗口关闭后一次
    if (_persistSuspended > 0) return;
    // 快照 = 全部手动/本地源（注册表）+ 视图里的接口源（Stage 7）：
    // 与当前选中项无关——文件夹单选只裁剪内存视图，快照永远完整，
    // 启动播种与备份才不丢源（文件夹模式下视图只有该文件夹的源）。
    final byKey = <String, T4Site>{};
    for (final s in _manualSites.values) {
      byKey[s.key] = s;
    }
    for (final s in sites) {
      byKey[s.key] = s;
    }
    // 脏检查短路（PERF B1-4）：无变更（启动 _rebuildSites 大多数情况）直接
    // 跳过三份快照全链（site box 写 + setting 快照 + JSON 备份 ≈0.2-1MB/次）
    final next = byKey.values.map((s) => s.toDbMap()).toList();
    if (const DeepCollectionEquality().equals(
      next,
      GStorage.site.get('sites'),
    )) {
      return;
    }
    GStorage.site.put('sites', next);
    _backupSiteConfig();
  }

  int _persistSuspended = 0;

  /// 批量落盘窗口：挂起期间 [_persistSites] 短路，窗口关闭统一落盘一次
  ///（本地源四路扫描的 N 次增量落盘 → 1 次）。可嵌套（计数归零才落盘）。
  Future<T> suspendPersistDuring<T>(Future<T> Function() fn) async {
    _persistSuspended++;
    try {
      return await fn();
    } finally {
      // box 已关（测试 tearDown/关停竞态）时让位——后台扫描的收尾落盘
      // 不允许炸出 HiveError（storage_quarantine_test 实锤）
      if (--_persistSuspended == 0 && GStorage.site.isOpen) {
        _persistSites();
      }
    }
  }

  SourceProfile? get activeProfile =>
      profiles.firstWhereOrNull((p) => p.id == activeProfileId.value);

  /// profile 站点数（设置页副标题展示）
  int profileSiteCount(String id) => _loadProfileSites(id).length;

  /// 源分类计数（「我的」页统计卡，2026-09-17）：在线=合成视图中的接口
  /// 配置源（减法：总数-手动-本地，自动含 _rebuildSites 自愈过滤差异）；
  /// 手动=manual_ 前缀手动单源；本地=本地扫描源。三者之和 = sites.length
  ({int online, int manual, int local}) get siteCounts {
    final manual = sites.where((s) => s.key.startsWith('manual_')).length;
    final local = sites
        .where((s) => !s.key.startsWith('manual_') && isManualOrLocalSite(s))
        .length;
    return (
      online: sites.length - manual - local,
      manual: manual,
      local: local,
    );
  }

  /// 启动时旧 configUrls → profiles 迁移（第一个设为 active），
  /// 逐个请求解析，完成后清空 configUrls。失败静默保留 profile（可手动刷新）。
  Future<void> _migrateConfigUrls() async {
    final urls = List<String>.from(configUrls);
    for (var i = 0; i < urls.length; i++) {
      final url = urls[i];
      final p = _createProfile(url, enabled: i == 0);
      profiles.add(p);
      try {
        final data = configMapOf(await T4Request.getConfig(url));
        if (data != null) {
          _storeLives(p.id, data);
          _storeParses(p.id, data);
          final result = _parseConfigInto(
            jsonEncode(data),
            p.url,
          );
          if (result != null) {
            _saveProfileSites(p.id, result);
          }
        }
      } catch (_) {
        // 迁移失败静默，profile 保留空站点集
      }
    }
    if (activeProfileId.value.isEmpty && profiles.isNotEmpty) {
      activeProfileId.value = profiles.first.id;
    }
    _persistProfiles();
    GStorage.site.put('configUrls', <String>[]);
    configUrls.clear();
    _rebuildSites();
  }

  // ============ profile 管理 ============

  SourceProfile _createProfile(String url, {bool enabled = false}) {
    // 取名：http 配置用 host；file:// 配置 host 恒空，取文件名（FILE-PROXY §C2，
    // 兜底仍用整串）
    String host = url;
    try {
      // 3.0.2：邮箱账号裸 '@' 的配置地址 Uri.parse 会抛错，catch
      // 后 host 停留在整串地址（含账号密码）当接口名；先剥
      // userinfo 再解析（与相对地址归一同一修法，trace_13）。
      final uri = Uri.parse(stripUrlUserInfo(url));
      if (uri.isScheme('FILE')) {
        final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
        if (segs.isNotEmpty) {
          final name = segs.last;
          final dot = name.lastIndexOf('.');
          host = dot > 0 ? name.substring(0, dot) : name;
        }
      } else {
        host = uri.host;
      }
    } catch (_) {}
    if (host.isEmpty) host = url;
    final id = _hash8(url);
    return SourceProfile(id: id, name: host, url: url, enabled: enabled);
  }

  static String _hash8(String s) {
    // FNV-1a 32bit 前 8 位十六进制（免 crypto 依赖的稳定短 id）
    var h = 0x811c9dc5;
    for (final code in s.codeUnits) {
      h ^= code;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// 导入配置 URL：创建 profile → 请求解析 → 写 profileSites → 重建 sites。
  /// 返回 null 表示请求/格式失败（profile 保留旧站点集）。
  Future<SourceProfile?> importConfigUrl(String url) async {
    if (url.isEmpty) return null;
    final existing = profiles.firstWhereOrNull((p) => p.url == url);
    final profile = existing ?? _createProfile(url);
    if (existing == null) {
      profiles.add(profile);
      _persistProfiles();
    }
    final ok = await refreshProfile(profile.id);
    return ok ? profiles.firstWhereOrNull((p) => p.id == profile.id) : null;
  }

  /// 刷新 profile：重新 GET → 覆盖 profileSites → 若为 active 则重建。
  /// [timeout] 拉取超时（null = 不额外限时，走 dio 自身配置）
  Future<bool> refreshProfile(String id, {Duration? timeout}) async {
    final profile = profiles.firstWhereOrNull((p) => p.id == id);
    if (profile == null || profile.url.isEmpty) return false;
    try {
      var respFuture = T4Request.getConfig(profile.url);
      if (timeout != null) respFuture = respFuture.timeout(timeout);
      final data = configMapOf(await respFuture);
      if (data == null) {
        debugPrint('[DSDEBUG] refreshProfile: configMapOf null');
        return false;
      }
      _storeLives(id, data);
      _storeParses(id, data);
      final list = _parseConfigMap(data, profile.url);
      if (list == null) {
        debugPrint('[DSDEBUG] refreshProfile: _parseConfigMap null');
        return false;
      }
      // 收录链×回收站互斥（R1-B）：接口源删除后不再随刷新回灌（恢复 =
      // 回收站出站，过滤自然放行）；过滤同时落 profileSites，防旧键复活
      final trashed = await SiteTrash.trashedSafeKeys();
      final kept = trashed.isEmpty
          ? list
          : list
              .where((s) => !trashed.contains(siteCheckSafeKeyOf(s.key)))
              .toList();
      _saveProfileSites(id, kept);
      final idx = profiles.indexWhere((p) => p.id == id);
      if (idx >= 0) {
        profiles[idx] = profiles[idx].copyWith(
          lastRefresh: DateTime.now().millisecondsSinceEpoch,
        );
        _persistProfiles();
      }
      if (id == activeProfileId.value) {
        _rebuildSites();
      }
      return true;
    } catch (e, s) {
      // 拉取失败诊断（七期盒子实锤：宽口径吞错导致「接口在但拉不到」
      // 无从定位——真实异常直出 logcat）
      debugPrint('[DSDEBUG] refreshProfile 拉取异常: $e\n${s.toString()}');
      return false;
    }
  }

  /// 启用 profile（radio 单选）：重建合成 sites；current 失效则取第一个。
  /// [noneProfileId] 表示「不使用接口」：全部 enabled 置 false，sites 只剩
  /// 手动/本地源（activeProfile getter 对哨兵自然返回 null，无需特判）。
  /// Stage 7：选 profile 即清文件夹选中（严格单选三选一）。
  Future<void> activateProfile(String id) async {
    activeProfileId.value = id;
    activeFolder.value = '';
    for (var i = 0; i < profiles.length; i++) {
      profiles[i] = profiles[i].copyWith(enabled: profiles[i].id == id);
    }
    _persistProfiles();
    _rebuildSites();
    profiles.refresh();
  }

  /// 选中导入文件夹（单选）：profile 切到「不使用接口」语义，重建后 sites
  /// 只剩该文件夹的源；current 失效则取第一个。首页经 HomeSiteFeed ever
  /// 自动 reload（与 activateProfile 同一条链，不补 reload）。
  Future<void> activateFolder(String folder) async {
    activeFolder.value = folder;
    activeProfileId.value = noneProfileId;
    for (var i = 0; i < profiles.length; i++) {
      profiles[i] = profiles[i].copyWith(enabled: false);
    }
    _persistProfiles();
    _rebuildSites();
    profiles.refresh();
  }

  /// 启动时后台静默刷新当前 profile（不阻塞 UI，失败静默）
  Future<void> silentRefreshActive() async {
    final id = activeProfileId.value;
    if (id.isEmpty) return;
    await refreshProfile(id);
  }

  /// 添加接口并立即激活（2026-09-17 需求）：创建/复用 profile → 切换启用 →
  /// 10s 超时拉取校验；宽口径失败（超时/网络错/解析 0 源）回退之前的接口。
  /// 失败接口保留（可手动重试/删除）。返回 null=成功；否则为 toast 文案。
  Future<String?> addAndActivateProfile(String url, {String? name}) async {
    if (url.isEmpty) return '地址为空';
    final prevActive = activeProfileId.value;
    // 回退要连文件夹选中一起还（Stage 7：文件夹模式下 prevActive 是哨兵，
    // 只还 profile 会把用户踢回「不使用接口」丢了文件夹）。
    final prevFolder = activeFolder.value;
    final existing = profiles.firstWhereOrNull((p) => p.url == url);
    final profile = existing ?? _createProfile(url);
    if (existing == null) {
      profiles.add(profile);
      _persistProfiles();
    }
    final trimmed = name?.trim() ?? '';
    if (trimmed.isNotEmpty && trimmed != profile.name) {
      renameProfile(profile.id, trimmed);
    }
    await activateProfile(profile.id);
    final ok = await refreshProfile(
      profile.id,
      timeout: const Duration(seconds: 10),
    );
    if (!ok || profileSiteCount(profile.id) == 0) {
      if (prevFolder.isNotEmpty) {
        await activateFolder(prevFolder);
      } else {
        await activateProfile(prevActive);
      }
      return ok ? '接口未发现可用源，已回退' : '拉取失败（超时或网络错误），已回退';
    }
    return null;
  }

  /// 换源弹层手动刷新：重新拉取当前启用接口配置 + 重扫各类本地源
  /// （docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §3.1）。
  /// 返回刷新前后的源数量差（新-旧）供 toast 文案；-1 表示接口刷新失败
  /// （本地源同步仍执行完成）。无启用 profile 视为成功（纯本地源场景）。
  Future<int> refreshActiveWithLocal() async {
    final before = sites.length;
    final id = activeProfileId.value;
    final ok = id.isEmpty ? true : await refreshProfile(id);
    await suspendPersistDuring(
      () => Future.wait([
        syncPyLocalSources(force: true),
        syncQjsLocalSources(),
        syncDr2LocalSources(),
        syncDrpy3LocalSources(),
        syncWebLocalSources(),
      ]),
    );
    if (!ok) return -1;
    return sites.length - before;
  }

  void renameProfile(String id, String name) {
    final idx = profiles.indexWhere((p) => p.id == id);
    if (idx >= 0) {
      profiles[idx] = profiles[idx].copyWith(name: name);
      _persistProfiles();
    }
  }

  /// 编辑接口 profile（名称+配置 URL 均可改，源管理「编辑」菜单）。
  /// URL 变化则重算 id（id=hash8(url)）、清理旧配置数据、迁移启用态并
  /// 重新拉取配置；仅改名走轻量路径。返回 null=成功，否则为错误提示。
  Future<String?> editProfile(String id, {String? name, String? url}) async {
    final idx = profiles.indexWhere((p) => p.id == id);
    if (idx < 0) return '接口不存在';
    final old = profiles[idx];
    final newName = (name ?? old.name).trim();
    final newUrl = (url ?? old.url).trim();
    if (newName.isEmpty) return '名称不能为空';
    if (newUrl.isEmpty) return '配置地址不能为空';
    if (newUrl == old.url) {
      if (newName != old.name) renameProfile(id, newName);
      return null;
    }
    // URL 变化：id 重算；同地址已存在则拒绝（importConfigUrl 的去重语义）
    final newId = _hash8(newUrl);
    if (profiles.any((p) => p.id == newId && p.id != id)) {
      return '已存在相同地址的接口';
    }
    final wasActive = activeProfileId.value == id;
    GStorage.site.delete(_profileSitesKey(old.id));
    // 源配置解析器与 profileSites 同生命周期（docs/t4/PARSE-MANAGE-DESIGN.md §2.2）
    GStorage.site.delete('profileParses:${old.id}');
    GStorage.site.delete('profileParsesDisabled:${old.id}');
    profiles[idx] = SourceProfile(
      id: newId,
      name: newName,
      url: newUrl,
      enabled: old.enabled,
    );
    if (wasActive) activeProfileId.value = newId;
    _persistProfiles();
    final ok = await refreshProfile(newId);
    if (!ok) {
      return '新地址拉取失败（名称与地址已保存，可再编辑或删除）';
    }
    if (wasActive) _rebuildSites();
    profiles.refresh();
    return null;
  }

  void removeProfile(String id) {
    profiles.removeWhere((p) => p.id == id);
    GStorage.site.delete(_profileSitesKey(id));
    GStorage.site.delete('profileParses:$id');
    GStorage.site.delete('profileParsesDisabled:$id');
    // 该接口的排序与选源记忆、无痕眼睛一并清（2.1.15/2.1.18），防删后重建
    // 同 id 接口复活旧记忆
    GStorage.site.delete('${_siteOrderPrefix}profile:$id');
    GStorage.site.delete('${_lastSiteScopePrefix}profile:$id');
    GStorage.site.delete('${_homeSiteScopePrefix}profile:$id');
    GStorage.site.delete('${_incognitoPrefix}profile:$id');
    if (activeProfileId.value == id) {
      activeProfileId.value = profiles.firstOrNull?.id ?? '';
      if (activeProfileId.value.isNotEmpty) {
        for (var i = 0; i < profiles.length; i++) {
          profiles[i] = profiles[i].copyWith(
            enabled: profiles[i].id == activeProfileId.value,
          );
        }
      }
    }
    _persistProfiles();
    _rebuildSites();
  }

  /// 拖拽排序（顺序仅影响展示）
  void reorderProfiles(int oldIndex, int newIndex) {
    if (newIndex > oldIndex) newIndex--;
    final p = profiles.removeAt(oldIndex);
    profiles.insert(newIndex.clamp(0, profiles.length), p);
    _persistProfiles();
  }

  // ============ 文件夹接口卡（2.2.3） ============

  /// 导入文件夹入列（FolderImport.importFolder 成功后调）：去重，Pref
  /// 与响应式镜像双写；同步由调用方跑（importFolder 已跑）。
  void addImportedFolder(String folder) {
    if (importedFolders.contains(folder)) return;
    final folders = [...Pref.importedSourceFolders, folder];
    Pref.importedSourceFolders = folders;
    importedFolders.assignAll(folders);
  }

  /// 文件夹重排（2.2.3，onReorderItem 已预校正口径）：整列就是导入列表，
  /// 直接移位；Pref 与响应式镜像双写。
  void reorderFolders(int oldIndex, int newIndex) {
    final folders = [...importedFolders];
    if (oldIndex < 0 ||
        oldIndex >= folders.length ||
        newIndex < 0 ||
        newIndex > folders.length) {
      return;
    }
    final item = folders.removeAt(oldIndex);
    var at = newIndex;
    if (at > folders.length) at = folders.length;
    folders.insert(at, item);
    Pref.importedSourceFolders = folders;
    importedFolders.assignAll(folders);
  }

  /// 文件夹重扫（2.2.3）：全量同步重扫全部导入文件夹（目标文件夹在其中），
  /// 新增/删除的文件进注册表；单文件夹定向扫没有更便宜的口径。
  Future<void> refreshFolder(String folder) async {
    await syncPyLocalSources(force: true);
    await syncQjsLocalSources();
    _rebuildSites();
  }

  // ============ 单源接口卡（2.2.4） ============

  /// 单源列表重建：注册表里不属于任何导入文件夹的手动/本地源，按
  /// Pref.singleSourceOrder 排（存序里的 key 按存序在前，未存序的追加
  /// 末尾、保持注册表相对顺序）。
  void _refreshSingleSources() {
    final order = Pref.singleSourceOrder;
    final rank = <String, int>{
      for (var i = 0; i < order.length; i++) order[i]: i,
    };
    final all = _manualSites.values
        .where((s) => folderOfSite(s) == null)
        .toList()
      ..sort((a, b) {
        final ra = rank[a.key];
        final rb = rank[b.key];
        if (ra != null && rb != null) return ra.compareTo(rb);
        if (ra != null) return -1;
        if (rb != null) return 1;
        return 0;
      });
    singleSources.value = all;
  }

  /// 单源重排（2.2.4，onReorderItem 已预校正口径）：整列就是单源列表，
  /// 直接移位；Pref 与响应式镜像双写。
  void reorderSingleSources(int oldIndex, int newIndex) {
    final keys = singleSources.map((s) => s.key).toList();
    if (oldIndex < 0 ||
        oldIndex >= keys.length ||
        newIndex < 0 ||
        newIndex > keys.length) {
      return;
    }
    final item = keys.removeAt(oldIndex);
    var at = newIndex;
    if (at > keys.length) at = keys.length;
    keys.insert(at, item);
    Pref.singleSourceOrder = keys;
    _refreshSingleSources();
  }

  /// 单源重扫（2.2.4）：全量同步重扫本地源（目标单源在其中），新增/删除
  /// 的文件进注册表；单文件定向扫没有更便宜的口径。
  Future<void> refreshSingleSources() async {
    await syncPyLocalSources(force: true);
    await syncQjsLocalSources();
    _rebuildSites();
  }

  /// 选中单源（2.2.4）：切到「不使用接口」（单源归属），再把该源设为
  /// 当前源；首页经 HomeSiteFeed ever 自动 reload。
  /// 2.2.8：同时把首页源也设成该单源——首页读的是 homeSite（homeSiteKey
  /// 驱动），只设 current 不改 homeSiteKey 时，_rebuildSites 会按本接口
  /// 记忆把首页源恢复成旧源，首页就一直停在旧源上、单源打不开（xu 录屏
  /// 实锤：切瓜子2K(1) 后首页仍是欣欣影视(PY) 且空白）。
  Future<void> activateSingleSite(T4Site s) async {
    await activateProfile(noneProfileId);
    setCurrent(s);
    setHomeSiteKey(s.key);
  }

  /// 删除文件夹（2.2.3）：只从列表拿掉，文件夹与文件留在手机上；该文件夹
  /// 的源从应用里拿掉（直接删注册表，不走缺失文件两轮待删——那是文件丢了的
  /// 兜底，主动删文件夹不等下一轮）。正在用的文件夹被删 → 切到下一个文件
  /// 夹，没有下一个就切上一个，都没有回「不使用接口」。
  void removeFolder(String folder) {
    // 先收该文件夹的源（删后 folderOfSite 认不出，故先收）。
    final keys = _manualSites.values
        .where((s) => siteInFolder(s, folder))
        .map((s) => s.key)
        .toList();
    final idx = importedFolders.indexOf(folder);
    final folders = [...Pref.importedSourceFolders]..remove(folder);
    Pref.importedSourceFolders = folders;
    importedFolders.assignAll(folders);
    for (final key in keys) {
      removeSite(key);
    }
    if (activeFolder.value == folder) {
      if (folders.isEmpty) {
        activeFolder.value = '';
      } else if (idx >= 0 && idx < folders.length) {
        activeFolder.value = folders[idx];
      } else {
        activeFolder.value = folders.last;
      }
      GStorage.site.put(SiteBoxKey.activeFolder, activeFolder.value);
    }
    _rebuildSites();
  }

  /// 文件夹改名（2.2.3）：手机上的文件夹跟着改名，改完重扫；返回 false
  /// 表示改名失败（目标已存在 / 权限不够 / 名字不合法），调用方 toast。
  Future<bool> renameFolder(String oldPath, String newName) async {
    final name = newName.trim();
    if (name.isEmpty || name.contains('/') || name.contains('\\')) {
      return false;
    }
    final newPath = p.join(p.dirname(oldPath), name);
    if (newPath == oldPath) return true; // 没改名，直接成功
    if (Directory(newPath).existsSync()) return false; // 已有同名文件夹
    try {
      await Directory(oldPath).rename(newPath);
    } catch (_) {
      return false;
    }
    final folders = Pref.importedSourceFolders
        .map((f) => f == oldPath ? newPath : f)
        .toList();
    Pref.importedSourceFolders = folders;
    importedFolders.assignAll(folders);
    if (activeFolder.value == oldPath) {
      activeFolder.value = newPath;
      GStorage.site.put(SiteBoxKey.activeFolder, newPath);
    }
    // 改名后重扫：py 同步的 unchanged 分支会把 api 换成新路径（2.2.3），
    // qjs 同款；内存索引与新增文件一并补齐。
    await syncPyLocalSources(force: true);
    await syncQjsLocalSources();
    _rebuildSites();
    return true;
  }

  /// 在线接口卡内拖拽排序（2.1.34，onReorderItem 已预校正口径）：只动
  /// 在线子集的相对顺序，本地接口位置不动。
  void reorderOnlineProfiles(int oldIndex, int newIndex) {
    _reorderProfileSubset(
      profiles.where(isOnlineProfile).toList(),
      oldIndex,
      newIndex,
    );
  }

  /// 本地接口子集内移动排序（2.1.34）：与 reorderOnlineProfiles 同口径，
  /// 供菜单「上移/下移」用。
  void reorderLocalProfiles(int oldIndex, int newIndex) {
    _reorderProfileSubset(
      profiles.where((p) => !isOnlineProfile(p)).toList(),
      oldIndex,
      newIndex,
    );
  }

  /// 子集内重排合并回全量（site_picker _onReorderItem 同款）：子集按
  /// 新顺序写回原来占的位置，子集外的接口不动。
  void _reorderProfileSubset(
    List<SourceProfile> subset,
    int oldIndex,
    int newIndex,
  ) {
    if (oldIndex < 0 ||
        oldIndex >= subset.length ||
        newIndex < 0 ||
        newIndex > subset.length) {
      return;
    }
    final item = subset.removeAt(oldIndex);
    var at = newIndex;
    if (at > subset.length) at = subset.length;
    subset.insert(at, item);
    final subsetIds = subset.map((p) => p.id).toSet();
    var si = 0;
    final merged = <SourceProfile>[
      for (final p in profiles)
        subsetIds.contains(p.id) ? subset[si++] : p,
    ];
    profiles.value = merged;
    _persistProfiles();
  }

  /// 拉取响应 → 配置 Map：dio 仅对「json content-type + 标准 JSON」解码成
  /// Map，JSON5 文本（单引号/注释）或 text/plain 的标准 JSON 都会原样返回
  /// 字符串——这里统一落 JsonUtils 容错解析兜底（失败返回 null）
  @visibleForTesting
  static Map<String, dynamic>? configMapOf(dynamic data) {
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is String) {
      final json = JsonUtils.parse(data);
      if (json is Map) return Map<String, dynamic>.from(json);
      // 图里藏配置（嗷呜 /tv 实锤）：响应是张小图 + `XXXXXXXX**` + Base64
      // 配置，直接解析失败时按这个记号解包再解析
      final embedded = unwrapEmbeddedConfig(data);
      if (embedded != null) return embedded;
      // 2423 加密配置（OK/微光同格式）：去空白以 2423 开头才试解，
      // 解不出仍回 null 走原失败路径，不影响正常配置。
      final decrypted = unwrap2423Config(data);
      if (decrypted != null) return decrypted;
    }
    return null;
  }

  /// 2423 加密配置解包（纯函数）：hex 解码后 `$#` 与 `#$` 之间是
  /// 密钥、末尾 13 字符是 IV（各补 '0' 到 16 字节），密文是 `#$`
  /// 之后、末尾 26 个 hex 字符之前那段，AES-128-CBC 解密后按末
  /// 字节去填充。任一步失败返回 null。
  @visibleForTesting
  static Map<String, dynamic>? unwrap2423Config(String text) {
    try {
      final compact = text.replaceAll(RegExp(r'\s'), '');
      if (!compact.startsWith('2423') || compact.length % 2 != 0) {
        return null;
      }
      final raw = utf8.decode(_hexToBytes(compact)).toLowerCase();
      final keyStart = raw.indexOf('\$#');
      final keyEnd = raw.indexOf('#\$');
      if (keyStart < 0 || keyEnd <= keyStart) return null;
      Uint8List pad16(String s) {
        final padded =
            s.length >= 16 ? s.substring(0, 16) : s.padRight(16, '0');
        return Uint8List.fromList(utf8.encode(padded));
      }

      final key = pad16(raw.substring(keyStart + 2, keyEnd));
      final iv = pad16(raw.substring(raw.length - 13));
      final ctStart = compact.indexOf('2324') + 4;
      final ctEnd = compact.length - 26;
      if (ctStart < 4 || ctEnd <= ctStart) return null;
      final plain = AesCbc.decrypt(
          key, iv, _hexToBytes(compact.substring(ctStart, ctEnd)));
      final padLen = plain.last;
      final body = (padLen >= 1 && padLen <= 16 && padLen <= plain.length)
          ? plain.sublist(0, plain.length - padLen)
          : plain;
      final json = JsonUtils.parse(utf8.decode(body));
      if (json is Map) return Map<String, dynamic>.from(json);
    } catch (_) {}
    return null;
  }

  static Uint8List _hexToBytes(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// 图里藏配置解包（纯函数）：在文本里找 `8 位字符 + **` 记号，取其后
  /// Base64 解码成 JSON 文本再解析；找不到记号、解码失败、解出不是
  /// Map 都返回 null。嗷呜 /tv 实锤：302 到的火焰图后跟
  /// `DhAHthsI2e**eyJ...`，解出 86 源配置，与站自己解密页结果一致。
  @visibleForTesting
  static Map<String, dynamic>? unwrapEmbeddedConfig(String text) {
    final match =
        RegExp(r'[A-Za-z0-9]{8}\*\*([A-Za-z0-9+/=]+)').firstMatch(text);
    if (match == null) return null;
    try {
      final decoded = utf8.decode(base64Decode(match.group(1)!));
      final json = JsonUtils.parse(decoded);
      if (json is Map) return Map<String, dynamic>.from(json);
    } catch (_) {}
    return null;
  }

  /// 解析配置 JSON 文本为站点列表（校验 sites 数组；type=4 T4 源 + type=3 中
  /// api 为 .py 的 hipy 源 / api 为 .js 的 TVBox 爬虫源自动进列表，
  /// docs/plugin/PY-PLUGIN-DESIGN.md §6.3、docs/plugin/QJS-PLUGIN-DESIGN.md §6.1）。
  /// [configUrl] = 配置文件下载地址：api/icon 相对路径（./ ../ 裸相对）以它为
  /// 基座归一成绝对（2026-09-19 todo4#15）。返回 null 表示格式错误。
  ///
  /// 离线单测直连（CMS 导入分流等，见 test/cms_client_test.dart）
  @visibleForTesting
  static List<T4Site>? parseConfigSitesForTest(
    String content,
    String configUrl,
  ) => _parseConfigInto(content, configUrl);

  static List<T4Site>? _parseConfigInto(String content, String configUrl) {
    final json = JsonUtils.parse(content);
    return json is Map ? _parseConfigMap(json, configUrl) : null;
  }

  /// file:// api 的 drpy3 内容嗅探（指南 §5.3 判别特征）：`defineSource(`
  /// 是 drpy3 API 独有（cat/dr2 源不会有）；dr2 特征（`var rule =`/
  /// `lang:'dr2'`）在先排除——漏判只是回落 qjs 与现状同，误判才是事故。
  /// 读失败/不存在一律 false（与 qjs 现状行为一致）。
  @visibleForTesting
  static bool sniffDrpy3File(String fileUrl) {
    try {
      final code = File(Uri.parse(fileUrl).toFilePath()).readAsStringSync();
      return code.contains('defineSource(') &&
          !code.contains('var rule =') &&
          !code.contains("lang:'dr2'") &&
          !code.contains('lang:"dr2"');
    } catch (_) {
      return false;
    }
  }

  /// Web 源 api 形态判定（docs/web/WEB-SOURCE-DESIGN.md §3.1 纯函数
  /// 单点维护）：`web://` 显式前缀（任意网页链接，含无后缀 API 站点），或
  /// `.html/.htm` 后缀（忽略大小写，覆盖在线 https?:// 与本地 file://）。
  /// 供 _parseConfigMap / addManualSite / web_source_store / 手动添加形态
  /// 感知复用。注意只看形态不看 type（type 维度由调用方判定）——与 isPy
  /// 判定同构。
  static bool isWebApi(String api) {
    final lower = api.toLowerCase();
    return lower.startsWith('web://') ||
        lower.endsWith('.html') ||
        lower.endsWith('.htm');
  }

  /// Web 源 api 归一化（手动添加/编辑/测活前置，2026-10-11「保证可用」）：
  /// - `web://http(s)://…` 原样（WebPane 剥前缀直载）
  /// - `web://file://…` 剥外层前缀 → `file://…`（否则 WebPane 对非 http
  ///   rest 会错拼 `https://file://`）
  /// - `file://…` 或 `/…` 裸本地路径的**目录形态**（无 .html/.htm 后缀）
  ///   自动补 `/index.html`（WebView 不能载目录，且无后缀 isWebApi 不
  ///   命中会落 t4 必挂）
  /// - 在线裸域名（`web://www.x.com` / `www.x.com`）原样（非目录语义）
  static String normalizeWebApi(String raw) {
    var api = raw.trim();
    if (api.isEmpty) return api;
    final lower = api.toLowerCase();
    if (lower.startsWith('web://')) {
      final rest = api.substring(6);
      if (rest.toLowerCase().startsWith('file://')) return rest;
      return api;
    }
    if (!lower.startsWith('http') &&
        !lower.endsWith('.html') &&
        !lower.endsWith('.htm') &&
        (lower.startsWith('file://') || api.startsWith('/'))) {
      return api.endsWith('/')
          ? '${api.substring(0, api.length - 1)}/index.html'
          : '$api/index.html';
    }
    return api;
  }

  /// T3 爬虫档 sourceType 解析（手动添加 t3 档，2026-10-11）：api 含 `.py`
  /// → py-online；含 `.js` → qjs-online（本地 js 统一 qjs-online，与
  /// _parseConfigInto 的在线/本地判定口径一致——本地差异由 api 形态表达）。
  /// 两者皆无 → null（表单提示「.py / .js 地址」）
  static String? t3SourceTypeOf(String api) {
    final lower = api.toLowerCase();
    if (lower.contains('.py')) return 'py-online';
    if (lower.contains('.js')) return 'qjs-online';
    return null;
  }

  /// 配置顶层 spider 字段（jar 位置串）：TVBox 规范是 `spider`，个别配置
  /// 用顶层 `jar`——spider 为空时回落 jar；两者都空返回 ''（调用方不填）。
  static String _topSpiderJar(Map json) {
    final spider = json['spider']?.toString().trim() ?? '';
    if (spider.isNotEmpty) return spider;
    return json['jar']?.toString().trim() ?? '';
  }

  /// jar 位置串归一：远程 `url;md5;hash` 与 http(s):// 原样透传（J1
  /// JarLoader 拆 md5 校验下载）；file:// 与手机绝对路径原样；其余相对串
  /// 以配置 URL 为基座归一（FongMi 0.1.110 修的相对 jar 解析同语义）。
  static String _normalizeJarLocation(String jar, String configUrl) {
    final raw = jar.trim();
    if (raw.isEmpty ||
        raw.startsWith('http://') ||
        raw.startsWith('https://') ||
        raw.startsWith('file://') ||
        raw.startsWith('/')) {
      return raw;
    }
    // `img+` 前缀（图里藏 jar，AVBox 同款写法）：前缀后的地址是绝对地址
    // 就原样透传（Java 侧 JarLoader 剥前缀再解包）；是相对地址就先对
    // 配置 URL 归一、再把前缀拼回去。不处理会被当成相对路径拼坏。
    if (raw.startsWith('img+')) {
      final inner = raw.substring(4);
      if (inner.startsWith('http://') ||
          inner.startsWith('https://') ||
          inner.startsWith('file://') ||
          inner.startsWith('/')) {
        return raw;
      }
      return 'img+${normalizeRelativeUrl(inner, [configUrl])}';
    }
    return normalizeRelativeUrl(raw, [configUrl]);
  }

  /// Map 直入重载（PERF B1-4）：refreshProfile 已持有解析后的 Map，省掉
  /// jsonEncode → 再 parse 的全量往返（大配置 1-2MB ≈10-50ms 主 isolate）
  static List<T4Site>? _parseConfigMap(Map json, String configUrl) {
    if (json['sites'] is! List) return null;
    final list = <T4Site>[];
    for (final raw in json['sites'] as List) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final typeStr = map['type']?.toString();
      final api = map['api']?.toString() ?? '';
      // type=3 混有多类源：api 含 .py 是本地可执行的 py 源；api 含 .js
      //（或 .js?，对齐 SpiderKind 判定）再分两族——**drpy3**（声明式源，由
      // QJS 引擎 bundle 跑，FILE-PROXY §C11）：快判 = `-dr3.js` 生态命名
      //（drpy-webpack 产物惯例）/ 路径含 `/dr3/` 段（对齐 sdcard spider/dr3
      // 目录语义），兜底 = file:// api 零成本读内容嗅探 `defineSource(`
      //（drpy3 API 独有，cat/dr2 源不会有；http 配置不嗅探，避免导入期
      // 批量下载脚本）；其余是 QuickJS 可执行的 TVBox 爬虫源
      //（cat 直连型/drpy2 引擎型）；type=0/1 是 CMS 资源站（t0 XML/t1 JSON，
      // docs/t4/CMS-ADAPTER-DESIGN.md）；type=3 + api 为 csp_XXX 是 jar 爬虫源
      //（DexClassLoader 加载 jar 执行，J3 放行；api 是 jar 里的类名不是地址）
      final isPy = typeStr == '3' && api.contains('.py');
      final isJs =
          typeStr == '3' &&
          !isPy &&
          (api.contains('.js?') || api.endsWith('.js'));
      // Web 源（type=3 家族 html 分支，docs/web/WEB-SOURCE-DESIGN.md
      // §3.1）：py/js 先判（防 .html.py/.html.js 极端文件名误判），未命中的
      // type=3 再判 html 形态（web:// 前缀或 .html/.htm 后缀）
      final isWeb = typeStr == '3' && !isPy && !isJs && isWebApi(api);
      final isCms = typeStr == '0' || typeStr == '1';
      // jar 爬虫源（type=3 + api 为 csp_XXX 爬虫类名）：api 不是文件/URL，
      // 是 jar 里的类名；jar 位置串在本站 jar 字段或配置顶层 spider 字段
      final isJar = typeStr == '3' &&
          !isPy &&
          !isJs &&
          !isWeb &&
          api.toLowerCase().startsWith('csp_');
      var isDr3 = false;
      if (isJs) {
        final na = normalizeRelativeUrl(api, [configUrl]);
        isDr3 = na.endsWith('-dr3.js') || na.contains('/dr3/');
        if (!isDr3 && na.startsWith('file://')) {
          isDr3 = sniffDrpy3File(na);
        }
      }
      if (!isPy && !isJs && !isCms && !isWeb && !isJar && typeStr != '4') {
        continue;
      }
      final site = T4Site.fromJson(map);
      if (site.key.isEmpty || site.api.isEmpty) continue;
      // 相对 api/icon 以配置 URL 为基座归一（isPy/isJs 的判定已在上面对
      // 原始串做完，这里归一不影响分流）
      site.api = normalizeRelativeUrl(site.api, [configUrl]);
      if (site.icon.isNotEmpty) {
        site.icon = normalizeRelativeUrl(site.icon, [configUrl]);
      }
      // ext 保守归一（FILE-PROXY §C2）：只认显式 ./ ../ 前缀——ext 还可能是
      // JSON 串/对象/数字串（fromJson 已 jsonEncode），裸相对与业务文本
      // 区分度太低，宁漏归一（源侧报错可见）不误伤（改写业务文本）
      final rawExt = map['ext'];
      if (rawExt is String &&
          (rawExt.startsWith('./') || rawExt.startsWith('../'))) {
        site.ext = normalizeRelativeUrl(rawExt, [configUrl]);
      }
      if (isPy) {
        // py Web 源：元数据严格照抄条目，api 保留原始脚本 URL（供下载/更新缓存），
        // 由插件本地执行；接口刷新时条目自动跟随增减
        site.sourceType = 'py-online';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isDr3) {
        // drpy3 Web 源（QJS 引擎）：api 保留归一后地址（file:// 由装载点
        // gatewayUrlOf 转代理拉取，http 原样）
        site.sourceType = 'drpy3-online';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isJs) {
        // qjs Web 源：api 保留原始脚本 URL（worker 首调时同步下载+缓存依赖），
        // 由 QJS 插件引擎在宿主进程内执行
        site.sourceType = 'qjs-online';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isCms) {
        // CMS 资源站（t0 XML / t1 JSON）：MacCMS 采集协议直连，CmsClient 适配
        site.sourceType = typeStr == '0' ? 'cms0' : 'cms1';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isWeb) {
        // Web 源（html 分支）：api 即 HTML 页面地址原样保留（在线直载 /
        // file:// 经网关加载 / web:// 剥前缀），WebView 渲染 + ds 桥
        site.sourceType = 'web';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isJar) {
        // jar 爬虫源：api 即爬虫类名（csp_XXX）——上面归一会把它拼成配置
        // 目录下的文件地址，这里恢复原始串（桥 call 的 api 参数原样要它）；
        // jar 位置串：本站 jar 字段优先（fromJson 已读），空则继承配置顶层
        // spider（FongMi Site.objectFrom 同语义）；相对路径以配置 URL 为
        // 基座归一，远程 url;md5;hash 与绝对路径原样透传（J1 JarLoader 处理）
        // 两条连续赋值改 cascade：cascade_invocations（#65 静态门，1581:9）
        site
          ..sourceType = 'jar-online'
          ..api = api.trim();
        if (site.jar.isEmpty) site.jar = _topSpiderJar(json);
        if (site.jar.isNotEmpty) {
          site.jar = _normalizeJarLocation(site.jar, configUrl);
        }
        // 主 jar 同口径归一后记下：站点 jar ≠ 主 jar 时桥侧挂载委托
        // （Init 解析与缺类兜底，2.2.58 VOX 包 xbpq.jar 实锤）。
        final topJar = _topSpiderJar(json);
        site.mainJar =
            topJar.isEmpty ? '' : _normalizeJarLocation(topJar, configUrl);
        if (site.category.isEmpty) site.category = '影视';
      }
      list.add(site);
    }
    return list;
  }

  // ============ 单源操作（合成视图层，原有 API 保留） ============

  void setCurrent(T4Site? site) {
    final old = current.value;
    if (old?.key != site?.key) {
      Audit.log(
        'site.switch',
        target: site?.name,
        before: {'key': old?.key},
        after: {'key': site?.key},
      );
    }
    current.value = site;
    if (site != null) {
      GStorage.site.put(LocalCacheKey.lastSiteKey, site.key);
      // 按接口记忆上次选的源（2.1.15）：切接口再切回，打开还是这个源；
      // 旧全局键照常写（兼容旧读取口径 + 升级迁移 fallback）
      GStorage.site.put('$_lastSiteScopePrefix$_siteScopeKey', site.key);
    }
    // 写完同步快照（2.1.19）：此前只写 Hive 不快照，box 一丢、启动从
    // 旧快照还原就回到旧源；切接口的记忆同款缺口，一并补上
    _backupSiteConfig();
  }

  /// 首页源：未指定时跟随点播当前源（homeSiteKey 空）；指向禁用源时
  /// 视作未配置（§3.2 回落集 = activeSites，禁用解除不复活旧配置）
  T4Site? get homeSite {
    final k = homeSiteKey.value;
    if (k == null || k.isEmpty) return current.value;
    // 启动守卫本会话跳过的问题源（2.1.19）：键还在，只是本次不跟它
    if (k == bootSkippedHomeKey) return current.value;
    final s = byKey(k);
    return (s != null && !isSiteDisabled(k)) ? s : current.value;
  }

  /// 设置首页源（null/空 = 恢复跟随点播）
  void setHomeSiteKey(String? key) {
    homeSiteKey.value = (key == null || key.isEmpty) ? null : key;
    if (homeSiteKey.value == null) {
      GStorage.site.delete('homeSiteKey');
    } else {
      GStorage.site.put('homeSiteKey', homeSiteKey.value!);
    }
    // 按接口记忆首页源（2.1.15）：切接口不再丢；取消（null）时本接口
    // 记忆一并清掉，下次打开该接口跟随点播
    final scopeKey = '$_homeSiteScopePrefix$_siteScopeKey';
    if (homeSiteKey.value == null) {
      GStorage.site.delete(scopeKey);
    } else {
      GStorage.site.put(scopeKey, homeSiteKey.value!);
    }
    // 写完同步快照（2.1.19）：此前只写 Hive 不快照，box 一丢、启动从
    // 旧快照还原就回到旧首页源；其它站点偏好写完都快照，只这里漏了
    _backupSiteConfig();
  }

  /// 当前选源作用域（2.1.15）：文件夹模式 → 文件夹路径；接口模式 →
  /// profile id；「不使用接口」→ none。排序与上次选源都按它分键存。
  String get _siteScopeKey => siteScopeKey;

  /// 当前选源作用域（公开口径）：聚合搜索勾选等按接口分键存的
  /// 消费方共用同一身份，避免各算各的导致串接口。
  String get siteScopeKey {
    if (isFolderMode) return 'folder:${activeFolder.value}';
    final p = activeProfile;
    if (p != null) return 'profile:${p.id}';
    return 'none';
  }

  /// 读本接口存的源顺序（2.1.15）：site box 里 `siteOrder:scope:<作用域>`
  /// 存 key 列表；无存序返回空。
  List<String> _readSiteOrder() =>
      (GStorage.site.get('$_siteOrderPrefix$_siteScopeKey') as List?)
          ?.whereType<String>()
          .toList() ??
      const [];

  /// 用户拖动顺序应用到合成视图（2.1.15）：存序里的 key 按存序排前面，
  /// 不在存序里的（新源/刷新回灌）追加末尾、保持原相对顺序。
  void _applySiteOrder() {
    final order = _readSiteOrder();
    if (order.isEmpty) return;
    final rank = <String, int>{
      for (var i = 0; i < order.length; i++) order[i]: i,
    };
    final inOrder = <T4Site>[];
    final rest = <T4Site>[];
    for (final s in sites) {
      if (rank.containsKey(s.key)) {
        inOrder.add(s);
      } else {
        rest.add(s);
      }
    }
    if (inOrder.isEmpty) return;
    inOrder.sort((a, b) => rank[a.key]!.compareTo(rank[b.key]!));
    sites.value = [...inOrder, ...rest];
  }

  /// 换源弹层拖动排序落盘（2.1.15）：只存当前视图里有的 key。删掉的源
  /// 不进存序，但存序里已有的删源 key 故意不清——刷新回灌的源按存序
  /// 回到原位；真删干净的 key 在应用时被忽略，下次拖动即被洗掉。
  /// 随后原地重排 sites（Obx 即时刷新）。
  void setSiteOrder(List<String> orderedKeys) {
    final live = sites.map((s) => s.key).toSet();
    GStorage.site.put(
      '$_siteOrderPrefix$_siteScopeKey',
      orderedKeys.where(live.contains).toList(),
    );
    _applySiteOrder();
  }

  /// 该作用域是否无痕（2.1.18）：缺 key = 睁眼，正常记历史
  bool isScopeIncognito(String scopeKey) =>
      GStorage.site.get('$_incognitoPrefix$scopeKey') == true;

  /// 当前作用域是否无痕（2.1.18）：详情页 _record() 门口拦历史写入用
  bool get isCurrentScopeIncognito => isScopeIncognito(_siteScopeKey);

  /// 接口眼睛开关（2.1.18）：true = 闭眼（该接口全无痕）；false = 睁眼，
  /// 删 key（缺 key 即默认睁眼，存量与默认一致）
  void setScopeIncognito(String scopeKey, bool incognito) {
    if (incognito) {
      GStorage.site.put('$_incognitoPrefix$scopeKey', true);
    } else {
      GStorage.site.delete('$_incognitoPrefix$scopeKey');
    }
  }

  // ===== 自定义标签页源作用域（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §三）=====
  // 特化 tab 的当前源独立于全局 current——「小说」tab 选源 A 不影响「点播」
  // tab，各 tab 各自记忆。照抄 homeSiteKey 范式泛化为按 tabId 的作用域表。

  /// tabId → 当前源（内存 Rx，供 ever 监听；懒建时恢复持久化记忆）
  final _scopedSites = <String, Rxn<T4Site>>{};

  static String _scopedStorageKey(String tabId) => 'lastSiteKey:tab:$tabId';

  /// tab 作用域 Rx（懒建 + 恢复持久化记忆；cfg 非空时无记忆懒初始化为
  /// 首个命中源）——特化 tab 消费方（VodController）ever 监听用。
  /// 命中集走 activeSites（禁用源不作为 tab 当前源，§五消费点 5）
  Rxn<T4Site> scopedRx(String tabId, {CustomTabConfig? cfg}) =>
      _scopedSites.putIfAbsent(tabId, () {
        final rx = Rxn<T4Site>();
        final k = GStorage.site.get(_scopedStorageKey(tabId))?.toString();
        if (k != null && k.isNotEmpty && !isSiteDisabled(k)) {
          rx.value = byKey(k);
        }
        if (rx.value == null && cfg != null) {
          final hit = matchSites(activeSites, cfg).firstOrNull;
          if (hit != null) {
            rx.value = hit;
            GStorage.site.put(_scopedStorageKey(tabId), hit.key);
          }
        }
        return rx;
      });

  /// 特化 tab 当前源：无记忆时懒初始化（cfg 非空才初始化——持久化记忆 →
  /// 过滤器首个命中源）；命中为空返回 null（页面走无可用源空态）
  T4Site? scopedSite(String tabId, {CustomTabConfig? cfg}) =>
      scopedRx(tabId, cfg: cfg).value;

  /// 写 + 持久化（tab 级换源入口）
  void setScopedSite(String tabId, T4Site site) {
    scopedRx(tabId).value = site;
    GStorage.site.put(_scopedStorageKey(tabId), site.key);
  }

  /// 作用域自愈（ShellController 在「源列表变化 / 配置保存启停」两时机驱动；
  /// 配置列表参数注入——本类不反向依赖配置持有方，红线 R2）：记忆源已删
  /// 或过滤器收窄后不再命中 → 回退首个命中源；配置已删的作用域整档清理
  /// （内存 Rx + 持久化 key，防 tag 泄漏同款纪律）
  void revalidateScopedSites(List<CustomTabConfig> configs) {
    for (final cfg in configs) {
      final rx = _scopedSites[cfg.id];
      if (rx == null) continue; // 无记忆无需自愈
      final cur = rx.value;
      // 记忆源已删/已禁用或过滤器收窄后不再命中 → 回退（§五消费点 5）
      if (cur != null &&
          byKey(cur.key) != null &&
          !isSiteDisabled(cur.key) &&
          matchCustomTab(cfg, cur)) {
        continue;
      }
      final hit = matchSites(activeSites, cfg).firstOrNull;
      rx.value = hit;
      if (hit != null) {
        GStorage.site.put(_scopedStorageKey(cfg.id), hit.key);
      } else {
        GStorage.site.delete(_scopedStorageKey(cfg.id));
      }
    }
    final liveIds = configs.map((c) => c.id).toSet();
    for (final id in _scopedSites.keys.toSet()) {
      if (!liveIds.contains(id)) {
        _scopedSites.remove(id)?.value = null;
        GStorage.site.delete(_scopedStorageKey(id));
      }
    }
  }

  void addSite(T4Site site) {
    // 注册表永远收录手动源（与选中项无关）；视图按单选过滤——文件夹模式下
    // 只有该文件夹的源进视图（同步/恢复/手动添加同口径，见 _rebuildSites）。
    if (isManualOrLocalSite(site)) {
      _manualSites[site.key] = site;
      _refreshSingleSources();
    }
    if (isFolderMode && !siteInFolder(site, activeFolder.value)) {
      _persistSites();
      return;
    }
    sites.removeWhere((s) => s.key == site.key);
    sites.add(site);
    // 冷启动自愈（2.1.1）：视图经本地同步入库填满、current 仍为空时补建
    //（启动快照为空 + 同步后补是典型路径；_rebuildSites 只在启动与切换时跑，
    // 同步的 addSite 不设 current，首页 precheck 会一直卡在「请先配置接口」）。
    // 只在无启用 profile 时补（接口模式下 current 归 profile 刷新管），
    // 选法与 _rebuildSites 同口径（首个未禁用源，退回首个源）。
    if (current.value == null && activeProfile == null) {
      setCurrent(
        sites.firstWhereOrNull((s) => !isSiteDisabled(s.key)) ??
            sites.firstOrNull,
      );
    }
    _persistSites();
  }

  void removeSite(String key) {
    _manualSites.remove(key);
    _refreshSingleSources();
    sites.removeWhere((s) => s.key == key);
    if (current.value?.key == key) {
      setCurrent(sites.firstOrNull);
    }
    _persistSites();
  }

  /// 软删进回收站（SOURCE-CHECK-DESIGN §3.3，D8 全部删除统一软删）：
  /// 每源写 trash JSON（原子写）→ 从合成视图移除 → 合并落盘（自动进
  /// SiteBackup 快照链）。**本地源真源文件保留原位不移动**（恢复时校验）。
  /// trash JSON 写失败不硬删（防误伤优先，返回数不含它）。
  /// [from] = manual|profile|check（回收站来源标注与审计），
  /// [verdictOf] 可带检测结论（检测页批量删除时随行）。
  Future<int> trashSites(
    Iterable<String> keys, {
    String from = 'manual',
    String Function(String key)? verdictOf,
  }) async {
    var n = 0;
    final removedKeys = <String>[];
    await suspendPersistDuring(() async {
      for (final key in keys) {
        final s = byKey(key);
        if (s == null) continue;
        try {
          await SiteTrash.writeEntry(
            s,
            from: from,
            verdict: verdictOf?.call(key) ?? '',
          );
        } catch (e) {
          debugPrint('[site] trash write failed for $key: $e');
          continue;
        }
        removeSite(key);
        if (homeSiteKey.value == key) setHomeSiteKey(null);
        removedKeys.add(key);
        n++;
      }
    });
    // R6 disabledKeys 生命周期：删除即清禁用态——回灌/恢复后为干净启用态
    //（禁用集不随条目复活，防「复活但不可见」迷惑态）；单点落盘含快照
    if (removedKeys.any(disabledKeys.contains)) {
      disabledKeys
        ..removeAll(removedKeys)
        ..refresh();
      _persistDisabledKeys();
    }
    // 同款生命周期：Web 默认全屏标志也不随删源保留（恢复后为默认关）
    for (final k in removedKeys.where(webFullscreenKeys.contains).toList()) {
      setWebFullscreenDefault(k, false);
    }
    Audit.log('site.trash', after: {'count': '$n', 'from': from});
    return n;
  }

  void updateSite(T4Site site) {
    if (_manualSites.containsKey(site.key)) {
      _manualSites[site.key] = site;
      _refreshSingleSources();
    }
    final idx = sites.indexWhere((s) => s.key == site.key);
    if (idx >= 0) {
      sites[idx] = site;
      _persistSites();
      if (current.value?.key == site.key) {
        setCurrent(site);
      }
    }
  }

  // ============ 换源弹窗删除/改名（2.1.7） ============

  /// 文件源判定（换源弹窗「删除列表和文件源」选项与改名文件联动只对
  /// 这五类本地文件源出现）：key 前缀归五家本地 store 管。
  static bool isFileBackedLocalSite(T4Site s) =>
      s.key.startsWith(PySourceStore.localKeyPrefix) ||
      s.key.startsWith(QjsSourceStore.localKeyPrefix) ||
      s.key.startsWith(Drpy3SourceStore.localKeyPrefix) ||
      s.key.startsWith(Dr2SourceStore.localKeyPrefix) ||
      s.key.startsWith(WebSourceStore.localKeyPrefix);

  /// 本地文件源的 key 前缀（改名时新 key = 前缀 + 新 stem）
  static String? _localKeyPrefixOf(T4Site s) {
    for (final p in [
      PySourceStore.localKeyPrefix,
      QjsSourceStore.localKeyPrefix,
      Drpy3SourceStore.localKeyPrefix,
      Dr2SourceStore.localKeyPrefix,
      WebSourceStore.localKeyPrefix,
    ]) {
      if (s.key.startsWith(p)) return p;
    }
    return null;
  }

  /// 本地文件源的显示名后缀（改名时从新名尾部剥掉它得文件 stem）：
  /// 各 store 的 displayNameSuffix 同款。
  static String? _localDisplaySuffix(T4Site s) {
    final key = s.key;
    if (key.startsWith(PySourceStore.localKeyPrefix)) {
      return PySourceStore.displayNameSuffix;
    }
    if (key.startsWith(QjsSourceStore.localKeyPrefix)) {
      return QjsSourceStore.displayNameSuffix;
    }
    if (key.startsWith(Drpy3SourceStore.localKeyPrefix)) {
      return Drpy3SourceStore.displayNameSuffix;
    }
    if (key.startsWith(Dr2SourceStore.localKeyPrefix)) {
      return Dr2SourceStore.displayNameSuffix;
    }
    if (key.startsWith(WebSourceStore.localKeyPrefix)) {
      return WebSourceStore.displayNameSuffix;
    }
    return null;
  }

  /// 本地文件源的磁盘路径（改名/连文件删除用）：py 走 PySourceStore
  /// （子目录 + 三形态解析）；qjs/drpy3 的 api 就是绝对路径；dr2 的
  /// ext 是 `file://绝对路径`；web 的 api 是文件或目录绝对路径。
  /// 非文件源返回 null。
  static String? _localFilePath(T4Site s) {
    final key = s.key;
    if (key.startsWith(PySourceStore.localKeyPrefix)) {
      return PySourceStore.localSourcePath(key);
    }
    if (key.startsWith(QjsSourceStore.localKeyPrefix) ||
        key.startsWith(Drpy3SourceStore.localKeyPrefix) ||
        key.startsWith(WebSourceStore.localKeyPrefix)) {
      return s.api.isEmpty ? null : s.api;
    }
    if (key.startsWith(Dr2SourceStore.localKeyPrefix)) {
      final ext = s.ext;
      return ext.startsWith('file://') ? ext.substring(7) : null;
    }
    return null;
  }

  /// 改名后其余字段原样带走的新条目（api/ext 按新文件路径回填）
  T4Site _renamedSite(
    T4Site site,
    String newKey,
    String newName,
    String newPath,
  ) {
    var api = site.api;
    var ext = site.ext;
    if (site.key.startsWith(QjsSourceStore.localKeyPrefix) ||
        site.key.startsWith(Drpy3SourceStore.localKeyPrefix) ||
        site.key.startsWith(WebSourceStore.localKeyPrefix) ||
        site.key.startsWith(PySourceStore.localKeyPrefix)) {
      api = newPath;
    } else if (site.key.startsWith(Dr2SourceStore.localKeyPrefix)) {
      ext = 'file://$newPath';
    }
    // py-local 的 api 自 2.1.21 起即新文件路径（与 qjs/drpy3/web 同口径）
    return T4Site(
      key: newKey,
      name: newName,
      api: api,
      ext: ext,
      jar: site.jar,
      searchable: site.searchable,
      quickSearch: site.quickSearch,
      filterable: site.filterable,
      mergeList: site.mergeList,
      icon: site.icon,
      category: site.category,
      fromProfile: site.fromProfile,
      sourceType: site.sourceType,
      moreActions: site.moreActions,
    );
  }

  /// 只换 api 的新条目（2.1.21 路径迁移用，其余字段原样带走）
  T4Site _withApi(T4Site site, String api) => T4Site(
        key: site.key,
        name: site.name,
        api: api,
        ext: site.ext,
        jar: site.jar,
        searchable: site.searchable,
        quickSearch: site.quickSearch,
        filterable: site.filterable,
        mergeList: site.mergeList,
        icon: site.icon,
        category: site.category,
        fromProfile: site.fromProfile,
        sourceType: site.sourceType,
        moreActions: site.moreActions,
      );

  /// 只改名的新条目（key 不变，手动/接口源改名用）
  T4Site _withName(T4Site site, String newName) => T4Site(
        key: site.key,
        name: newName,
        api: site.api,
        ext: site.ext,
        jar: site.jar,
        searchable: site.searchable,
        quickSearch: site.quickSearch,
        filterable: site.filterable,
        mergeList: site.mergeList,
        icon: site.icon,
        category: site.category,
        fromProfile: site.fromProfile,
        sourceType: site.sourceType,
        moreActions: site.moreActions,
      );

  /// 改名迁移（2.1.10）：禁用/默认全屏/搜索选中 key 跟随新 key。
  /// 历史/收藏的迁移由 renameSite 内直接调 HistoryService /
  /// FavoriteService 的 migrateSiteKey（同层 L3 互引，仅类型引用，
  /// 无顶层初始化依赖）。
  void _migrateRenameKeys(String oldKey, String newKey) {
    if (disabledKeys.contains(oldKey)) {
      disabledKeys
        ..remove(oldKey)
        ..add(newKey)
        ..refresh();
      _persistDisabledKeys();
    }
    if (webFullscreenKeys.contains(oldKey)) {
      setWebFullscreenDefault(oldKey, false);
      setWebFullscreenDefault(newKey, true);
    }
    // 搜索勾选按作用域分键：全部作用域的 selected/known 一并跟随
    GStorage.migrateSearchSiteKey(oldKey, newKey);
    // 源排序与按接口记忆（2.1.15）：改名 key 跟随，否则改名后源掉到
    // 末尾、上次选源记忆失效。扫全部作用域键（改名的源可能在任一接口
    // 的存序/记忆里）；toMap() 是快照，循环内写盘安全。
    for (final k in GStorage.site.toMap().keys) {
      final ks = k.toString();
      if (ks.startsWith(_siteOrderPrefix)) {
        final order = (GStorage.site.get(ks) as List?)
            ?.whereType<String>()
            .toList();
        if (order != null && order.contains(oldKey)) {
          GStorage.site.put(ks, [
            for (final x in order) x == oldKey ? newKey : x,
          ]);
        }
      } else if (ks.startsWith(_lastSiteScopePrefix) ||
          ks.startsWith(_homeSiteScopePrefix)) {
        if (GStorage.site.get(ks)?.toString() == oldKey) {
          GStorage.site.put(ks, newKey);
        }
      }
    }
  }

  /// 改名（换源弹窗铅笔入口，2.1.7）：只改名字。
  /// - 本地文件源：磁盘文件同步改名（同目录、新 stem、原后缀），key 跟随
  ///   新文件；py 改名后触发一次强制同步收敛路径索引与 sha 基线。
  /// - 手动源：只改记录名。
  /// - 接口源：写入名称覆盖表（配置文件本身不动）。
  /// 返回 null = 成功；非 null = 失败原因文案（调用方 toast）。
  Future<String?> renameSite(T4Site site, String newName) async {
    final name = newName.trim();
    if (name.isEmpty) return '名称不能为空';
    if (name.contains(RegExp(r'[/\\:*?"<>|]'))) {
      return '名称不能包含 / \\ : * ? " < > |';
    }
    if (name == site.name) return null;
    // 接口源：只记覆盖表（配置文件不动），视图当场改名
    if (!isManualOrLocalSite(site)) {
      final overrides = _siteNameOverrides();
      overrides[site.key] = name;
      _saveSiteNameOverrides(overrides);
      updateSite(_withName(site, name));
      return null;
    }
    // 手动源：只改记录名
    if (site.key.startsWith('manual_')) {
      updateSite(_withName(site, name));
      return null;
    }
    // 本地文件源：文件改名 + key 跟随
    if (!isFileBackedLocalSite(site)) {
      // 兜底：本地源但无文件路径可循（键异常）——只改记录名，
      // 下次同步可能按磁盘名刷回
      updateSite(_withName(site, name));
      return null;
    }
    final prefix = _localKeyPrefixOf(site);
    if (prefix == null) return '该源不支持改名';
    final suffix = _localDisplaySuffix(site) ?? '';
    var stem = name;
    if (suffix.isNotEmpty && stem.endsWith(suffix)) {
      stem = stem.substring(0, stem.length - suffix.length).trim();
    }
    if (stem.isEmpty) return '名称不能为空';
    final newKey = '$prefix$stem';
    if (newKey == site.key) return null;
    if (byKey(newKey) != null || _manualSites.containsKey(newKey)) {
      return '已有同名源';
    }
    final oldPath = _localFilePath(site);
    if (oldPath == null ||
        FileSystemEntity.typeSync(oldPath) ==
            FileSystemEntityType.notFound) {
      return '源文件不存在，无法改名';
    }
    final isDir =
        FileSystemEntity.typeSync(oldPath) == FileSystemEntityType.directory;
    final parent = File(oldPath).parent.path;
    final ext = isDir ? '' : oldPath.substring(oldPath.lastIndexOf('.'));
    final newPath = '$parent/$stem$ext';
    if (FileSystemEntity.typeSync(newPath) != FileSystemEntityType.notFound) {
      return '已有同名文件';
    }
    // py 三形态同 stem 共 key：新 stem 下任一形态已存在都会撞 key
    if (site.key.startsWith(PySourceStore.localKeyPrefix)) {
      for (final morph in const ['.py', '.pyc', '.so']) {
        if (morph == ext) continue;
        if (FileSystemEntity.typeSync('$parent/$stem$morph') !=
            FileSystemEntityType.notFound) {
          return '已有同名文件';
        }
      }
    }
    try {
      if (isDir) {
        Directory(oldPath).renameSync(newPath);
      } else {
        File(oldPath).renameSync(newPath);
      }
    } catch (e) {
      return '改名失败：$e';
    }
    final renamed = _renamedSite(site, newKey, '$stem$suffix', newPath);
    _manualSites.remove(site.key);
    _manualSites[newKey] = renamed;
    _refreshSingleSources();
    final idx = sites.indexWhere((s) => s.key == site.key);
    if (idx >= 0) sites[idx] = renamed;
    _persistSites();
    if (current.value?.key == site.key) setCurrent(renamed);
    if (homeSiteKey.value == site.key) setHomeSiteKey(newKey);
    // 改名迁移（2.1.10）：禁用/默认全屏/搜索选中 key 跟随新 key，
    // 否则改名后禁用态翻回启用、搜索勾选丢失
    _migrateRenameKeys(site.key, newKey);
    // 历史/收藏迁移（2.1.10）：旧 key 的条目迁到新 key（box + 内存
    // RxMap 同步迁，value 里嵌的 site.key 一并改），否则旧条目卡在
    // 「源已删除」、进度与片头片尾记忆全丢
    if (Get.isRegistered<HistoryService>()) {
      HistoryService.to.migrateSiteKey(site.key, newKey);
    }
    if (Get.isRegistered<FavoriteService>()) {
      FavoriteService.to.migrateSiteKey(site.key, newKey);
    }
    if (site.key.startsWith(PySourceStore.localKeyPrefix)) {
      // 收敛 py 路径索引与 sha 基线（新 key 无 applied 记录时同步会重刷
      // 头元数据，值与改名后一致）
      unawaited(syncPyLocalSources(force: true));
    }
    return null;
  }

  /// 换源弹窗「删除列表源」（2.1.7，2.1.10 修）：只从列表拿掉，文件/接口
  /// 配置不动，刷新后还能回来——本地文件源与接口源都不写回收站，只
  /// removeSite（本地：同步重扫即回；接口：profile 刷新重解析即回，
  /// profile 持久层不动；写回收站会被 refreshProfile 的 trashedSafeKeys
  /// 拦住、刷新回不来——2.1.7 旧实现错写回收站，弹窗文案与之矛盾）。
  /// 手动源：无重扫可回，进回收站（回收站恢复）。
  Future<void> deleteListOnly(T4Site site) async {
    if (site.key.startsWith('manual_')) {
      await trashSites([site.key], from: 'picker');
    } else {
      removeSite(site.key);
    }
  }

  /// 换源弹窗「删除列表和文件源」（2.1.7）：连磁盘上的源文件一起删，
  /// 删了就没了（不写回收站）。仅文件源有效；源文件已不在时只清列表。
  /// 返回 null = 成功；非 null = 失败原因文案。
  Future<String?> deleteSiteWithFile(T4Site site) async {
    if (!isFileBackedLocalSite(site)) return '该源没有本地文件';
    final path = _localFilePath(site);
    if (path != null) {
      try {
        if (site.key.startsWith(PySourceStore.localKeyPrefix)) {
          await PySourceStore.deleteLocal(site.key);
        } else {
          final type = FileSystemEntity.typeSync(path);
          if (type == FileSystemEntityType.directory) {
            Directory(path).deleteSync(recursive: true);
          } else if (type == FileSystemEntityType.file) {
            File(path).deleteSync();
          }
          if (site.key.startsWith(Drpy3SourceStore.localKeyPrefix)) {
            unawaited(Drpy3SpiderClient.invalidate(site.key));
          }
        }
      } catch (e) {
        return '删除文件失败：$e';
      }
    }
    removeSite(site.key);
    return null;
  }

  /// 当前源三元组（供详情/收藏/历史携带）
  SiteTuple? get currentTuple {
    final s = current.value;
    if (s == null) return null;
    return SiteTuple(
      key: s.key,
      api: s.api,
      ext: s.ext,
      sourceType: s.sourceType,
    );
  }

  SiteTuple tupleOf(T4Site s) =>
      SiteTuple(key: s.key, api: s.api, ext: s.ext, sourceType: s.sourceType);

  T4Site? byKey(String? key) =>
      key == null ? null : sites.firstWhereOrNull((s) => s.key == key);

  /// 任意接口/手动源里是否已有该 key（2.2.13：回收站恢复的冲突判定——
  /// byKey 只查当前接口视图，跨接口的源会被误判「不存在」而重复恢复；
  /// 查原始持久化，不套 py/qjs-online 可用性过滤——冲突判定只认 key 在不在）。
  bool siteExists(String key) {
    if (_manualSites.containsKey(key)) return true;
    for (final p in profiles) {
      if (_loadProfileSites(p.id).any((s) => s.key == key)) return true;
    }
    return false;
  }

  /// push_agent 站点（宽松匹配 endsWith，兼容 drpyS_push_agent，docs/t4/PUSH-PROTOCOL.md）
  T4Site? get pushAgent => sites.firstWhereOrNull(
    (s) => s.key == 'push_agent' || s.key.endsWith('push_agent'),
  );

  /// 配置 JSON 顺带取出 lives 按 profile 分键存 box（`profileLives:<id>`，
  /// 与 parses 的 `profileParses:<id>` 同构；docs/player/LIVE-DESIGN.md：
  /// 不新增请求）。切接口时 `_rebuildSites` 调 `applyProfileLives` 把
  /// 当前接口的 lives 注入全局 'lives' 键——此前 lives 只存全局键、切接口
  /// 不换 lives，本地包的直播源切过去也显示不出来（电视源为空）。
  /// 空列表也存（该接口确实无 lives），与「从未存过」区分开。
  static void _storeLives(String profileId, dynamic json) {
    final lives = json is Map ? json['lives'] : null;
    if (lives is List) {
      GStorage.site.put('profileLives:$profileId', lives);
    }
  }

  /// active profile 变更/刷新后注入该接口的 lives 到全局 'lives' 键
  /// （电视页 `LiveSource.allFromConfig` 的读口径）；分键不存在（老版本
  /// 数据、该 profile 还没刷新过）时不动全局键，沿用旧全局 lives。
  static void applyProfileLives(String profileId) {
    final raw = GStorage.site.get('profileLives:$profileId');
    if (raw is List) {
      GStorage.site.put('lives', raw);
    }
  }

  /// 配置 JSON 顺带取出 parses 存 site box（docs/t4/PARSE-MANAGE-DESIGN.md §2.2，
  /// 与 lives 同款不新增请求）；字段缺失/null 清旧键
  static void _storeParses(String profileId, dynamic json) {
    final parses = json is Map ? json['parses'] : null;
    ParseManager.storeProfileParses(
      profileId,
      parses is List ? parses : null,
    );
  }

  /// 手动导入 profile（id 固定，多次导入 upsert 同槽；url 空=非接口型）。
  /// 无可用接口 profile 时承接 importConfigJson 的源——有归属才能在切换
  /// 其他接口时正确换血，不再泄漏成无主源叠加（2026-09-17 治理）
  SourceProfile _ensureManualImportProfile() {
    final existing = profiles.firstWhereOrNull((p) => p.url.isEmpty);
    if (existing != null) return existing;
    final p = SourceProfile(id: 'manual_import', name: '手动导入', url: '');
    profiles.add(p);
    _persistProfiles();
    return p;
  }

  /// 从配置 JSON 文本导入（校验含 sites 数组，仅启用 type===4）。
  /// 有 active 接口 profile 时并入该 profile；否则并入手动导入 profile
  /// 并激活（源不进无主区，杜绝叠加）。
  ({int added, int updated}) importConfigJson(String content) {
    dynamic json;
    try {
      json = JsonUtils.parse(content);
    } catch (_) {}
    final parsed = _parseConfigInto(content, '');
    if (parsed == null) {
      throw const FormatException('配置格式错误：缺少 sites 数组');
    }
    var added = 0;
    var updated = 0;
    final active = activeProfile;
    if (active != null && active.url.isNotEmpty) {
      // 并入 active profile 站点集
      if (json is Map) _storeLives(active.id, json);
      final currentList = _loadProfileSites(active.id);
      for (final site in parsed) {
        final idx = currentList.indexWhere((s) => s.key == site.key);
        if (idx >= 0) {
          currentList[idx] = site;
          updated++;
        } else {
          currentList.add(site);
          added++;
        }
      }
      _saveProfileSites(active.id, currentList);
      _rebuildSites();
    } else {
      // 无可用接口 profile：并入手动导入 profile 并激活（有归属不叠加）
      final p = _ensureManualImportProfile();
      if (json is Map) _storeLives(p.id, json);
      final list = _loadProfileSites(p.id);
      for (final site in parsed) {
        final idx = list.indexWhere((s) => s.key == site.key);
        if (idx >= 0) {
          list[idx] = site;
          updated++;
        } else {
          list.add(site);
          added++;
        }
      }
      _saveProfileSites(p.id, list);
      if (activeProfileId.value == p.id) {
        _rebuildSites();
      } else {
        activateProfile(p.id);
      }
    }
    return (added: added, updated: updated);
  }

  /// 手动添加单源（sourceType：'t4' 默认 / 'cms0' CMS-XML / 'cms1' CMS-JSON /
  /// 'web' Web 源）。三开关缺省对齐 T4Site（可搜 / 不可快搜 / 可筛选）；
  /// sourceType 未显式指定时 api 命中 Web 形态（web:// 前缀或 .html/.htm
  /// 后缀）自动按 'web' 入库，type 缺省按 3 处理（Web 源设计 §3.1）
  void addManualSite({
    required String name,
    required String api,
    String ext = '',
    String? sourceType,
    int searchable = 1,
    int quickSearch = 0,
    int filterable = 1,
  }) {
    final key = 'manual_${DateTime.now().millisecondsSinceEpoch}';
    addSite(
      T4Site(
        key: key,
        name: name,
        api: api,
        ext: ext,
        sourceType: sourceType ?? (isWebApi(api) ? 'web' : 't4'),
        searchable: searchable,
        quickSearch: quickSearch,
        filterable: filterable,
      ),
    );
    current.value ??= sites.lastOrNull;
  }

  /// 导出全部源为 JSON 字符串
  String exportSites() {
    return const JsonEncoder.withIndent('  ').convert({
      'sites': sites.map((s) => s.toDbMap()).toList(),
    });
  }

  void importSites(String content) => importConfigJson(content);

  void addConfigUrl(String url) {
    if (url.isEmpty || configUrls.contains(url)) return;
    configUrls.add(url);
    GStorage.site.put('configUrls', configUrls.toList());
  }

  void removeConfigUrl(String url) {
    configUrls.remove(url);
    GStorage.site.put('configUrls', configUrls.toList());
  }
}
