import 'dart:async' show unawaited;

import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/services/music/lx_chart_service.dart';
import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/lx_platform_state.dart';
import 'package:ds_player/services/music/lx_source_service.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 榜单/歌单展示件（推荐页与歌单页共用）：平台切换 chips、
/// 歌单封面卡、榜单行、播放量文案。

const lxBrowsePlatforms = lxBrowsePlatformKeys;

/// 播放量文案：12345 → 1.2万，123456789 → 1.2亿
String playCountText(int count) {
  if (count <= 0) return '';
  if (count >= 100000000) {
    return '${(count / 100000000).toStringAsFixed(1)}亿';
  }
  if (count >= 10000) return '${(count / 10000).toStringAsFixed(1)}万';
  return '$count';
}

/// 平台切换行（酷我/QQ音乐/网易云）
class LxPlatformChips extends StatelessWidget {
  const LxPlatformChips({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final String selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          for (final p in lxBrowsePlatforms)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: DsFocusable(
                showBadge: false,
                borderRadius: 999,
                focusFill: true,
                onActivate: () => onSelected(p),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onSelected(p),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 6),
                    decoration: BoxDecoration(
                      color:
                          selected == p ? AppColors.primary : AppColors.bgHover,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      LxPlatform.nameOf(p),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: selected == p
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: selected == p
                            ? AppColors.bgSurface
                            : AppColors.text2,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}


/// 平台切换钮（xu 2026-12-15/16 纠正）：下拉只列当前
/// LX 音源声明的全部平台，声明了的全部可选，不再有灰掉
/// 的「暂不支持浏览/当前音源不支持」行；未知 key 名字用
/// 音源声明的 name。音源本身切换在音乐设置→音源管理。
class LxPlatformSwitcher extends StatelessWidget {
  const LxPlatformSwitcher({super.key});

  static const _dotColors = <String, Color>{
    LxPlatform.wy: Color(0xFFE05252),
    LxPlatform.kg: Color(0xFF4A90D9),
    LxPlatform.kw: Color(0xFFF08A24),
    LxPlatform.tx: Color(0xFF2EA05A),
    LxPlatform.mg: Color(0xFF8E44AD),
    LxPlatform.qs: Color(0xFF00B8A9),
    LxPlatform.joox: Color(0xFF7C4DFF),
    LxPlatform.jo: Color(0xFF7C4DFF),
    LxPlatform.bl: Color(0xFFFB7299),
    LxPlatform.local: Color(0xFF7A7A7A),
  };

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final current = lxCurrentPlatform.value;
      final svc = LxSourceService.to;
      final source = svc.current;
      final keys = lxPlatformKeysForDeclared(svc.currentDeclaredKeys);
      return PopupMenuButton<String>(
        tooltip: '切换平台',
        initialValue: current,
        onSelected: (p) => lxCurrentPlatform.value = p,
        itemBuilder: (_) => [
          PopupMenuItem<String>(
            enabled: false,
            child: Text(
              source == null
                  ? '未导入音源 · 平台'
                  : '当前音源：${source.name} · 平台',
              style: TextStyle(fontSize: 12, color: AppColors.text3),
            ),
          ),
          for (final p in keys) _item(p, current, svc),
        ],
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(vertical: 7),
          decoration: BoxDecoration(
            color: _dotColors[current] ?? AppColors.primary,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                LxPlatform.shortNameOf(current),
                style: const TextStyle(
                  fontSize: 13.5,
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Icon(Icons.arrow_drop_down_rounded,
                  size: 18, color: Colors.white),
            ],
          ),
        ),
      );
    });
  }

  PopupMenuItem<String> _item(
      String p, String current, LxSourceService svc) {
    final label = svc.declaredNameOf(p);
    return PopupMenuItem<String>(
      value: p,
      child: Row(
        children: [
          CircleAvatar(
            radius: 11,
            backgroundColor: _dotColors[p] ?? AppColors.primary,
            child: Text(
              label.substring(0, 1),
              style: const TextStyle(
                  fontSize: 11,
                  color: Colors.white,
                  fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 10),
          Text(
            label,
            style: TextStyle(
              fontSize: 14,
              color: p == current ? AppColors.primary : AppColors.text1,
              fontWeight:
                  p == current ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
          if (p == current) ...[
            const SizedBox(width: 24),
            Icon(Icons.check_rounded, size: 18, color: AppColors.primary),
          ],
        ],
      ),
    );
  }
}

/// 歌单封面卡、榜单行、播放量文案。

const lxBrowsePlatforms = lxBrowsePlatformKeys;

/// 播放量文案：12345 → 1.2万，123456789 → 1.2亿
String playCountText(int count) {
  if (count <= 0) return '';
  if (count >= 100000000) {
    return '${(count / 100000000).toStringAsFixed(1)}亿';
  }
  if (count >= 10000) return '${(count / 10000).toStringAsFixed(1)}万';
  return '$count';
}

/// 平台切换行（酷我/QQ音乐/网易云）
class LxPlatformChips extends StatelessWidget {
  const LxPlatformChips({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final String selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          for (final p in lxBrowsePlatforms)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: DsFocusable(
                showBadge: false,
                borderRadius: 999,
                focusFill: true,
                onActivate: () => onSelected(p),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onSelected(p),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 6),
                    decoration: BoxDecoration(
                      color:
                          selected == p ? AppColors.primary : AppColors.bgHover,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      LxPlatform.nameOf(p),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: selected == p
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: selected == p
                            ? AppColors.bgSurface
                            : AppColors.text2,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}


/// 歌单封面（空图给音符占位）
class LxCoverBox extends StatelessWidget {
  const LxCoverBox({super.key, required this.cover, required this.size});

  final String cover;
  final double size;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: size,
        height: size,
        child: cover.isEmpty
            ? ColoredBox(
                color: AppColors.bgHover,
                child: Icon(Icons.queue_music_rounded,
                    color: AppColors.text3, size: size * 0.42),
              )
            : T4Image(cover,
                width: size, height: size, cacheWidth: (size * 3).round()),
      ),
    );
  }
}

/// 推荐歌单网格卡：封面 + 播放量角标 + 名字两行
class LxPlaylistGridCard extends StatelessWidget {
  const LxPlaylistGridCard({
    super.key,
    required this.ref,
    required this.onTap,
  });

  final LxPlaylistRef ref;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final plays = playCountText(ref.playCount);
    return DsFocusable(
      showBadge: false,
      borderRadius: 12,
      onActivate: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  LxCoverBox(cover: ref.cover, size: 120),
                  if (plays.isNotEmpty)
                    Positioned(
                      right: 6,
                      top: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: AppColors.bgApp.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.play_arrow_rounded,
                                size: 11, color: AppColors.text1),
                            const SizedBox(width: 2),
                            Text(
                              plays,
                              style: TextStyle(
                                  fontSize: 10, color: AppColors.text1),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text(
              ref.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: AppColors.text1,
              ),
            ),
            if (ref.desc.isNotEmpty)
              Text(
                ref.desc,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: AppColors.text3),
              ),
          ],
        ),
      ),
    );
  }
}

/// 榜单/歌单列表行：封面 + 名字 + 预览/描述 + 播放量
class LxPlaylistRow extends StatelessWidget {
  const LxPlaylistRow({
    super.key,
    required this.ref,
    required this.onTap,
  });

  final LxPlaylistRef ref;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final plays = playCountText(ref.playCount);
    final sub = [
      if (ref.preview.isNotEmpty) ref.preview.first,
      if (ref.preview.isEmpty && ref.desc.isNotEmpty) ref.desc,
      if (plays.isNotEmpty) '播放 $plays',
      if (ref.trackCount > 0) '${ref.trackCount} 首',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DsFocusable(
        showBadge: false,
        borderRadius: 12,
        onActivate: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              borderRadius: BorderRadius.circular(12),
              border: AppColors.cardBorder,
              boxShadow: AppColors.cardShadow,
            ),
            child: Row(
              children: [
                LxCoverBox(cover: ref.cover, size: 52),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        ref.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text1,
                        ),
                      ),
                      if (sub.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          sub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12, color: AppColors.text2),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(Icons.chevron_right_rounded,
                    size: 20, color: AppColors.text3),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 分区标题行（排行榜/推荐歌单/我的歌单），可带右侧动作
class MusicSectionTitle extends StatelessWidget {
  const MusicSectionTitle({super.key, required this.title, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: AppColors.text1,
            ),
          ),
          const Spacer(),
          ?trailing,
        ],
      ),
    );
  }
}

/// 分区加载失败行（平台降级：只挂本分区，带重试）
class MusicSectionError extends StatelessWidget {
  const MusicSectionError({
    super.key,
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: AppColors.bgHover.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(Icons.cloud_off_outlined,
                size: 17, color: AppColors.text2),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: TextStyle(fontSize: 12.5, color: AppColors.text2),
              ),
            ),
            TextButton(onPressed: onRetry, child: const Text('重试')),
          ],
        ),
      ),
    );
  }
}

/// 平台浏览分区（排行榜 + 推荐歌单）：推荐页与歌单页共用，
/// 数据按平台缓存于静态表（两页互通、切平台不重拉），
/// 单分区失败只挂本分区并可重试，另一分区照常显示。
/// [chartsAsRows] 排行榜行式（歌单页）/横滑卡（推荐页）；
/// 推荐歌单恒为三列网格。下拉刷新由外层 RefreshIndicator
/// 调 [LxBrowseSectionsState.reload] 触发。
class LxBrowseSections extends StatefulWidget {
  const LxBrowseSections({
    super.key,
    required this.platform,
    required this.onOpen,
    this.chartsAsRows = false,
    this.section = 'all',
    this.category = '热门',
  });

  final String platform;
  final ValueChanged<LxPlaylistRef> onOpen;
  final bool chartsAsRows;

  /// all=排行榜+推荐歌单 / charts=只排行榜 / playlists=只推荐歌单
  final String section;

  /// 推荐歌单分类（热门/短视频/经典/情歌/伤感/怀旧）
  final String category;

  @override
  State<LxBrowseSections> createState() => LxBrowseSectionsState();
}

class _BrowseData {
  List<LxPlaylistRef>? charts;
  List<LxPlaylistRef>? playlists;
  String chartsError = '';
  String playlistsError = '';
  bool loading = false;
}

class LxBrowseSectionsState extends State<LxBrowseSections> {
  static final _cache = <String, _BrowseData>{};

  _BrowseData get _data => _cache.putIfAbsent(
      '${widget.platform}|${widget.category}', _BrowseData.new);

  @override
  void initState() {
    super.initState();
    if (_data.charts == null && _data.playlists == null) {
      unawaited(_load());
    }
  }

  @override
  void didUpdateWidget(LxBrowseSections oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.platform != widget.platform ||
            oldWidget.category != widget.category) &&
        _data.charts == null &&
        _data.playlists == null &&
        !_data.loading) {
      unawaited(_load());
    }
  }

  /// 强制重拉当前平台（下拉刷新/分区重试）
  Future<void> reload() => _load(force: true);

  Future<void> _load({bool force = false}) async {
    final data = _data;
    if (data.loading) return;
    if (!force && data.charts != null && data.playlists != null) return;
    data.loading = true;
    if (mounted) setState(() {});
    // 两分区独立成败：一个挂了不连累另一个
    await Future.wait([
      () async {
        try {
          data
            ..charts = await LxChartService.fetchCharts(widget.platform)
            ..chartsError = '';
        } catch (e) {
          data.chartsError = '排行榜加载失败：$e';
        }
      }(),
      () async {
        try {
          data
            ..playlists = await LxChartService.fetchRecommendPlaylists(
                widget.platform,
                category: widget.category)
            ..playlistsError = '';
        } catch (e) {
          data.playlistsError = '推荐歌单加载失败：$e';
        }
      }(),
    ]);
    data.loading = false;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    final charts = data.charts;
    final playlists = data.playlists;
    final showCharts = widget.section != 'playlists';
    final showPlaylists = widget.section != 'charts';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showCharts && widget.section == 'all')
          const MusicSectionTitle(title: '排行榜'),
        if (showCharts) ...[
        if (charts == null && data.chartsError.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (charts == null || charts.isEmpty)
          MusicSectionError(
            message: data.chartsError.isEmpty
                ? '排行榜暂时没有内容'
                : data.chartsError,
            onRetry: () => unawaited(reload()),
          )
        else if (widget.section == 'charts')
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 14,
              crossAxisSpacing: 12,
              childAspectRatio: 0.60,
            ),
            itemCount: charts.length,
            itemBuilder: (context, i) => LxPlaylistGridCard(
              ref: charts[i],
              onTap: () => widget.onOpen(charts[i]),
            ),
          )
        else if (widget.chartsAsRows)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              children: [
                for (final ref in charts)
                  LxPlaylistRow(ref: ref, onTap: () => widget.onOpen(ref)),
              ],
            ),
          )
        else
          SizedBox(
            height: 158,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: charts.length,
              separatorBuilder: (context, i) => const SizedBox(width: 12),
              itemBuilder: (context, i) => SizedBox(
                width: 104,
                child: LxPlaylistGridCard(
                  ref: charts[i],
                  onTap: () => widget.onOpen(charts[i]),
                ),
              ),
            ),
          ),
        ],
        if (showPlaylists && widget.section == 'all')
          const MusicSectionTitle(title: '推荐歌单'),
        if (showPlaylists) ...[
        if (playlists == null && data.playlistsError.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (playlists == null || playlists.isEmpty)
          MusicSectionError(
            message: data.playlistsError.isEmpty
                ? '推荐歌单暂时没有内容'
                : data.playlistsError,
            onRetry: () => unawaited(reload()),
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 14,
              crossAxisSpacing: 12,
              childAspectRatio: 0.60,
            ),
            itemCount: playlists.length,
            itemBuilder: (context, i) => LxPlaylistGridCard(
              ref: playlists[i],
              onTap: () => widget.onOpen(playlists[i]),
            ),
          ),
        ],
      ],
    );
  }
}
