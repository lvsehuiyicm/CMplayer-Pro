import 'dart:async' show unawaited;
import 'package:ds_player/common/widgets/instant_route.dart';

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/pages/music/lx_source_manage_page.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/island_overlay.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐设置：音源 / 播放 / 外观 / 下载四板块（收藏/历史在
/// 歌单页大卡，xu 2026-12-15）。底栏状态机后不再是「我的」
/// tab，由推荐页右上齿轮推入（embedded=false 带标题栏返回）；
/// 每项都接真实开关或动作，不做假开关。
class MusicSettingsPage extends StatefulWidget {
  final bool embedded;

  const MusicSettingsPage({super.key, this.embedded = true});

  @override
  State<MusicSettingsPage> createState() => _MusicSettingsPageState();
}

class _MusicSettingsPageState extends State<MusicSettingsPage>
    with WidgetsBindingObserver {
  bool _islandPermPending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从悬浮窗授权页回来：查一次授权结果明说，不让用户猜给了没给
    if (state != AppLifecycleState.resumed || !_islandPermPending) return;
    _islandPermPending = false;
    unawaited(() async {
      final acc = await IslandOverlay.isAccessibilityEnabled();
      final ok = await IslandOverlay.isPermissionGranted();
      if (!mounted) return;
      SmartDialog.showToast(
        acc
            ? '灵动岛无障碍已开启，点胶囊本身就能展开'
            : ok
                ? '小岛会出现，但点胶囊本身没反应，要点胶囊下边；开无障碍后点胶囊就能展开'
                : '还没允许悬浮窗，小岛出不来，点开关可再去允许',
      );
    }());
  }

  // 音质选项按当前音源声明（审计：音质与声明脱节）
  List<String> get _qualitys => LxSourceService.to.declaredQualitys;

  String _qualityLabel(String q) => lxQualityLabel(q);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      appBar: widget.embedded
          ? null
          : AppBar(toolbarHeight: 48, title: const Text('音乐设置')),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
            12, 8, 12, 110 + MediaQuery.paddingOf(context).bottom),
        children: [
          _section('音源', [
            Obx(() {
              final all = LxSourceService.to.sources;
              final on = all.where((e) => e.enabled).length;
              final cur = LxSourceService.to.current;
              // 同步段读 currentId，切换当前源后副标题跟随
              final curId = LxSourceService.to.currentId.value;
              return _tile(
                icon: Icons.library_music_outlined,
                title: '音源管理',
                subtitle: all.isEmpty
                    ? '还没导入音源，导入后可播放在线音乐'
                    : '当前使用：${cur?.name ?? '无'}'
                        '${curId.isEmpty && cur != null ? '（自动首选）' : ''}'
                        ' · 共 ${all.length} 个，启用 $on 个，点进切换',
                onTap: () =>
                    goInstant<void>(() => const LxSourceManagePage()),
              );
            }),
            _tile(
              icon: Icons.system_update_outlined,
              title: '检查音源更新',
              subtitle: '重新拉取链接导入的音源，有新版自动覆盖',
              onTap: () => unawaited(_checkSourceUpdates()),
            ),
          ]),
          _section('播放', [
            _choiceTile(
              icon: Icons.high_quality_outlined,
              title: '默认播放音质',
              value: _qualityLabel(Pref.lxMusicQuality),
              onTap: () => unawaited(_pickQuality(
                current: Pref.lxMusicQuality,
                onPick: (q) => Pref.lxMusicQuality = q,
              )),
            ),
            Obx(() {
              final c = MusicController.to;
              // 同步段读 Rx 注册依赖
              final title = c.modeTitle;
              final icon = c.modeIcon;
              return _choiceTile(
                icon: icon,
                title: '播放方式',
                value: title,
                onTap: () => unawaited(_pickPlayMode()),
              );
            }),
            Obx(() {
              final c = MusicController.to;
              final remain = c.sleepRemainingSec.value;
              final after = c.sleepAfterCurrent.value;
              return _choiceTile(
                icon: Icons.bedtime_outlined,
                title: '定时关闭',
                value: remain > 0
                    ? '剩 ${remain ~/ 60} 分 ${remain % 60} 秒'
                    : after
                        ? '播完当前歌曲停'
                        : '未开启',
                onTap: () => unawaited(_pickSleepTimer()),
              );
            }),
            SwitchListTile(
              secondary: const Icon(Icons.lyrics_outlined),
              title: const Text('默认显示歌词'),
              subtitle: const Text('进播放页先看歌词，不看唱片'),
              value: Pref.musicLyricDefaultShow,
              onChanged: (v) =>
                  setState(() => Pref.musicLyricDefaultShow = v),
            ),
          ]),
          _section('外观', [
            _choiceTile(
              icon: Icons.brightness_6_outlined,
              title: '主题模式',
              value: switch (Pref.themeMode) {
                ThemeMode.light => '亮色',
                ThemeMode.dark => '暗色',
                ThemeMode.system => '跟随系统',
              },
              onTap: () => unawaited(_pickThemeMode()),
            ),
            if (Pref.themeMode != ThemeMode.light)
              SwitchListTile(
                secondary: const Icon(Icons.dark_mode_outlined),
                title: const Text('纯黑主题（OLED）'),
                subtitle: const Text('暗色底压至纯黑，省电且更沉浸'),
                value: Pref.isPureBlackTheme,
                onChanged: (v) {
                  GStorage.setting.put('isPureBlackTheme', v);
                  ThemeUtils.bumpRevision();
                  setState(() {});
                },
              ),
            ListTile(
              leading: const Icon(Icons.format_size_outlined),
              title: const Text('歌词字号'),
              subtitle: Text(
                '当前 ${(Pref.musicLyricFontScale * 100).round()}%',
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(56, 0, 16, 8),
              child: TvSlider(
                value: Pref.musicLyricFontScale,
                min: 0.8,
                max: 1.4,
                divisions: 12,
                label: '${(Pref.musicLyricFontScale * 100).round()}%',
                onChanged: (v) =>
                    setState(() => Pref.musicLyricFontScale = v),
              ),
            ),
          ]),
          _section('后台', [
            SwitchListTile(
              title: const Text('后台灵动岛'),
              subtitle: const Text('退到桌面时在状态栏保留音乐小岛（点胶囊需无障碍服务）'),
              value: Pref.musicIslandBg,
              onChanged: (v) => unawaited(_setIslandBg(v)),
            ),
          ]),
          _section('下载', [
            Obx(() => _tile(
                  icon: Icons.folder_outlined,
                  title: '下载目录',
                  subtitle: LocalMusicService.to.dir.value.isEmpty
                      ? '默认目录'
                      : LocalMusicService.to.dir.value,
                  onTap: () => unawaited(_pickDownloadDir()),
                )),
            _choiceTile(
              icon: Icons.high_quality_outlined,
              title: '下载音质',
              value: Pref.musicDownloadQuality.isEmpty
                  ? '跟随播放音质'
                  : _qualityLabel(Pref.musicDownloadQuality),
              onTap: () => unawaited(_pickDownloadQuality()),
            ),
            _choiceTile(
              icon: Icons.layers_outlined,
              title: '同时下载任务数',
              value: '${Pref.musicDownloadConcurrency} 个',
              onTap: () => unawaited(_pickConcurrency()),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.wifi_outlined),
              title: const Text('仅 WiFi 下载'),
              subtitle: const Text('移动数据下不开始下载，省流量'),
              value: Pref.musicDownloadWifiOnly,
              onChanged: (v) {
                setState(() => Pref.musicDownloadWifiOnly = v);
                // 关掉限制后排队等 WiFi 的任务立即开下，
                // 不等下次入队/网络变化才补泵
                if (!v) MusicDownloadService.to.pumpQueue();
              },
            ),
            Obx(() {
              final tasks = MusicDownloadService.to.tasks;
              final active = tasks.values
                  .where((t) =>
                      t.status == MusicDownloadStatus.downloading ||
                      t.status == MusicDownloadStatus.queued)
                  .length;
              return _tile(
                icon: Icons.download_outlined,
                title: '下载管理',
                subtitle: active > 0 ? '$active 个任务进行中' : '查看下载进度和结果',
                onTap: () => unawaited(showDownloadSheet(context)),
              );
            }),
          ]),
        ],
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: AppColors.text2,
              ),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              borderRadius: BorderRadius.circular(16),
              border: AppColors.cardBorder,
              boxShadow: AppColors.cardShadow,
            ),
            child: Column(children: children),
          ),
        ],
      ),
    );
  }

  Widget _tile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.chevron_right, size: 20),
      onTap: onTap,
    );
  }

  Widget _choiceTile({
    required IconData icon,
    required String title,
    required String value,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(value, style: TextStyle(color: AppColors.text2)),
          const Icon(Icons.chevron_right, size: 20),
        ],
      ),
      onTap: onTap,
    );
  }

  Future<T?> _pick<T>({
    required String title,
    required List<(T, String)> options,
    required T current,
  }) {
    return showAppSheetBox<T>(
      context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            for (final (value, label) in options)
              ListTile(
                title: Text(label),
                trailing: value == current
                    ? Icon(Icons.check, color: AppColors.primary)
                    : null,
                onTap: () => Navigator.of(sheetContext).pop(value),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }



  /// 检查更新：链接导入的音源逐个按原链接重拉（同内容 md5 覆盖、
  /// 新内容替换旧版）；本地文件导入的无链接可查，如实说明。
  Future<void> _checkSourceUpdates() async {
    final linked = LxSourceService.to.sources
        .where((e) => e.origin == 'link' && e.originUrl.isNotEmpty)
        .toList();
    if (linked.isEmpty) {
      SmartDialog.showToast('没有链接导入的音源，本地文件导入的请重新导入新版');
      return;
    }
    SmartDialog.showLoading(msg: '正在检查音源更新…');
    var updated = 0;
    var failed = 0;
    for (final entry in linked) {
      try {
        final fresh = await LxSourceService.to.importFromLink(entry.originUrl);
        if (fresh.id != entry.id) updated++;
      } catch (_) {
        failed++;
      }
    }
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(failed > 0
        ? '检查完成：$updated 个有更新，$failed 个拉取失败'
        : updated > 0
            ? '已更新 $updated 个音源'
            : '音源已是最新');
  }

  Future<void> _setIslandBg(bool v) async {
    setState(() => Pref.musicIslandBg = v);
    if (!v) {
      // 关开关立即收岛，不等下次退后台
      await IslandOverlay.hide();
      return;
    }
    if (!await IslandOverlay.isAccessibilityEnabled()) {
      // 点胶囊本身需要无障碍悬浮层盖过状态栏；没开岛也能出现，
      // 但只能点胶囊下边一带展开，所以开启时直接引导去开
      _islandPermPending = true;
      await IslandOverlay.requestAccessibility();
      SmartDialog.showToast('请开启「CMplayer Pro 灵动岛」无障碍服务，点胶囊本身才能展开');
    } else if (!await IslandOverlay.isPermissionGranted()) {
      _islandPermPending = true;
      await IslandOverlay.requestPermission();
      SmartDialog.showToast('请允许「显示在其他应用上层」，回桌面时小岛才会出现');
    } else {
      SmartDialog.showToast('已开启，播放音乐时退到桌面小岛会出现');
    }
  }

  Future<void> _pickQuality({
    required String current,
    required ValueChanged<String> onPick,
  }) async {
    final picked = await _pick<String>(
      title: '默认播放音质',
      options: [for (final q in _qualitys) (q, _qualityLabel(q))],
      current: current,
    );
    if (picked == null) return;
    setState(() => onPick(picked));
  }

  Future<void> _pickDownloadQuality() async {
    final picked = await _pick<String>(
      title: '下载音质',
      options: [
        ('', '跟随播放音质'),
        for (final q in _qualitys) (q, _qualityLabel(q)),
      ],
      current: Pref.musicDownloadQuality,
    );
    if (picked == null) return;
    setState(() => Pref.musicDownloadQuality = picked);
  }

  Future<void> _pickPlayMode() async {
    final c = MusicController.to;
    final current = c.shuffle.value ? 'shuffle' : c.mode.value.name;
    final picked = await _pick<String>(
      title: '播放方式',
      options: const [
        ('sequence', '顺序播放'),
        ('listLoop', '列表循环'),
        ('oneLoop', '单曲循环'),
        ('shuffle', '随机播放'),
      ],
      current: current,
    );
    if (picked == null) return;
    if (picked == 'shuffle') {
      c.setShuffle(true, remind: false);
    } else {
      c.selectMode(PlayRepeatMode.values.byName(picked), remind: false);
    }
  }

  Future<void> _pickSleepTimer() async {
    final picked = await _pick<int>(
      title: '定时关闭',
      options: const [
        (0, '不开启'),
        (15, '15 分钟后停'),
        (30, '30 分钟后停'),
        (45, '45 分钟后停'),
        (60, '60 分钟后停'),
        (-1, '播完当前歌曲停'),
      ],
      current: -2,
    );
    if (picked == null) return;
    final c = MusicController.to;
    if (picked == 0) {
      c.setSleepTimer();
    } else if (picked == -1) {
      c.setSleepTimer(afterCurrent: true);
    } else {
      c.setSleepTimer(minutes: picked);
    }
  }


  Future<void> _pickThemeMode() async {
    final picked = await _pick<ThemeMode>(
      title: '主题模式',
      options: const [
        (ThemeMode.light, '亮色'),
        (ThemeMode.dark, '暗色'),
        (ThemeMode.system, '跟随系统'),
      ],
      current: Pref.themeMode,
    );
    if (picked == null) return;
    GStorage.setting.put('themeMode', picked.index);
    ThemeUtils.bumpRevision();
    setState(() {});
  }

  Future<void> _pickDownloadDir() async {
    final path = await PathPicker.pickDirectory();
    if (path == null || path.isEmpty) return;
    final ok = await LocalMusicService.to.setMainDir(path);
    if (ok) {
      SmartDialog.showToast('下载目录已更新，新下载落到这里');
    }
  }

  Future<void> _pickConcurrency() async {
    final picked = await _pick<int>(
      title: '同时下载任务数',
      options: const [(1, '1 个'), (2, '2 个'), (3, '3 个')],
      current: Pref.musicDownloadConcurrency,
    );
    if (picked == null) return;
    setState(() => Pref.musicDownloadConcurrency = picked);
    MusicDownloadService.to.pumpQueue();
  }
}
