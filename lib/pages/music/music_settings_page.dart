import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/models/common/play_repeat_mode.dart';
import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/pages/music/lx_source_manage_page.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/music/widgets/download_sheet.dart';
import 'package:ds_player/services/infra/path_picker.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_user_library_service.dart';
import 'package:ds_player/services/music/music_widget_spec.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 音乐「我的」就是设置（xu 2026-12-14：点我的直接是设置，
/// 不要再单独做个设置入口）：顶部收藏/历史入口 + 音源 / 播放 /
/// 外观 / 下载四板块。每项都接真实开关或动作，不做假开关。
class MusicSettingsPage extends StatefulWidget {
  const MusicSettingsPage({super.key});

  @override
  State<MusicSettingsPage> createState() => _MusicSettingsPageState();
}

class _MusicSettingsPageState extends State<MusicSettingsPage> {
  static const _qualitys = ['128k', '320k', 'flac'];
  static const _qualityLabels = {
    '128k': '标准 128k',
    '320k': '高品质 320k',
    'flac': '无损 FLAC',
  };

  String _qualityLabel(String q) => _qualityLabels[q] ?? q;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      body: ListView(
        padding: EdgeInsets.fromLTRB(
            12, 8, 12, 110 + MediaQuery.paddingOf(context).bottom),
        children: [
          _section('我的音乐', [
            Obx(() => _tile(
                  icon: Icons.favorite_outline_rounded,
                  title: '我喜欢',
                  subtitle: MusicFavoriteService.to.favorites.isEmpty
                      ? '还没有收藏的歌曲'
                      : '收藏了 ${MusicFavoriteService.to.favorites.length} 首',
                  onTap: () => Get.to<void>(
                      () => const MusicLibraryPage(initialTab: 0)),
                )),
            Obx(() => _tile(
                  icon: Icons.history_rounded,
                  title: '播放历史',
                  subtitle: MusicUserLibraryService.to.history.isEmpty
                      ? '还没有播放历史'
                      : '最近播放 ${MusicUserLibraryService.to.history.length} 首',
                  onTap: () => Get.to<void>(
                      () => const MusicLibraryPage(initialTab: 2)),
                )),
          ]),
          _section('音源', [
            Obx(() {
              final all = LxSourceService.to.sources;
              final on = all.where((e) => e.enabled).length;
              return _tile(
                icon: Icons.library_music_outlined,
                title: '音源管理',
                subtitle: all.isEmpty
                    ? '还没导入音源，导入后可播放在线音乐'
                    : '已导入 ${all.length} 个，启用 $on 个',
                onTap: () =>
                    Get.to<void>(() => const LxSourceManagePage()),
              );
            }),
            _tile(
              icon: Icons.file_open_outlined,
              title: '导入本地音源文件',
              subtitle: '选择洛雪 js 音源文件，可多选',
              onTap: () => unawaited(_importLocal()),
            ),
            _tile(
              icon: Icons.link_outlined,
              title: '在线链接导入音源',
              subtitle: '粘贴洛雪音源脚本的链接',
              onTap: () => unawaited(_importLink()),
            ),
            _tile(
              icon: Icons.system_update_outlined,
              title: '检查音源更新',
              subtitle: '重新拉取链接导入的音源，有新版自动覆盖',
              onTap: () => unawaited(_checkSourceUpdates()),
            ),
            _choiceTile(
              icon: Icons.high_quality_outlined,
              title: '默认播放音质',
              value: _qualityLabel(Pref.lxMusicQuality),
              onTap: () => unawaited(_pickQuality(
                current: Pref.lxMusicQuality,
                onPick: (q) => Pref.lxMusicQuality = q,
              )),
            ),
          ]),
          _section('播放', [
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
            Obx(() {
              final form = MusicController.to.widgetForm.value;
              return _choiceTile(
                icon: Icons.bubble_chart_outlined,
                title: '前台挂件',
                value: musicWidgetFormTitle(form),
                onTap: () => unawaited(_pickWidgetForm()),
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
              onChanged: (v) =>
                  setState(() => Pref.musicDownloadWifiOnly = v),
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

  Future<void> _importLocal() async {
    try {
      final (ok, errors) = await LxSourceService.to.importLocalFiles();
      if (ok == 0 && errors.isEmpty) return;
      SmartDialog.showToast(errors.isEmpty
          ? '已导入 $ok 个音源'
          : '已导入 $ok 个，失败 ${errors.length} 个：${errors.first}');
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
    }
  }

  Future<void> _importLink() async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('在线链接导入音源'),
        content: ClearableTextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '粘贴洛雪音源脚本链接',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    if (url == null || url.isEmpty) return;
    SmartDialog.showLoading(msg: '正在下载音源…');
    try {
      final entry = await LxSourceService.to.importFromLink(url);
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast(entry.lastError.isEmpty
          ? '已导入「${entry.name}」'
          : '已导入「${entry.name}」，但初始化未通过：${entry.lastError}');
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('导入失败：$e');
    }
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

  Future<void> _pickWidgetForm() async {
    final picked = await _pick<MusicWidgetForm>(
      title: '前台挂件',
      options: [
        for (final f in MusicWidgetForm.values) (f, musicWidgetFormTitle(f)),
      ],
      current: MusicController.to.widgetForm.value,
    );
    if (picked == null) return;
    MusicController.to.setWidgetForm(picked);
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
    await LocalMusicService.to.setMainDir(path);
    SmartDialog.showToast('下载目录已更新，新下载落到这里');
  }

  Future<void> _pickConcurrency() async {
    final picked = await _pick<int>(
      title: '同时下载任务数',
      options: const [(1, '1 个'), (2, '2 个'), (3, '3 个')],
      current: Pref.musicDownloadConcurrency,
    );
    if (picked == null) return;
    setState(() => Pref.musicDownloadConcurrency = picked);
  }
}
