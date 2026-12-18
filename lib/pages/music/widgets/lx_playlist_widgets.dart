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
        // 平台钮不要颜色（xu 2026-12-18）：普通无色样式，
        // 与未选中的歌单/排行榜钮一样，能点选就行
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(vertical: 7),
          decoration: BoxDecoration(
            color: AppColors.bgSurface,
            borderRadius: BorderRadius.circular(999),
            border: AppColors.cardBorder,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                LxPlatform.shortNameOf(current),
                style: TextStyle(
                  fontSize: 13.5,
                  color: AppColors.text2,
                ),
              ),
              Icon(Icons.arrow_drop_down_rounded,
                  size: 18, color: AppColors.text2),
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

/// 歌单封面：有图显图；无图/加载失败给彩色渐变封面卡
/// （照网易榜单样式：渐变底 + 白色大字标题，颜色按标题
/// 固定取色），绝不再灰色音符占位（xu 0.0.35）。
class LxCoverBox extends StatelessWidget {
  const LxCoverBox({
    super.key,
    required this.cover,
    required this.size,
    this.title = '',
  });

  final String cover;
  final double size;
  final String title;

  static const _gradients = <(Color, Color)>[
    (Color(0xFFE05252), Color(0xFF8E2DE2)),
    (Color(0xFFF08A24), Color(0xFFE05252)),
    (Color(0xFF2EA05A), Color(0xFF40A096)),
    (Color(0xFF4A90D9), Color(0xFF5A82DC)),
    (Color(0xFFFB7299), Color(0xFFC85A78)),
    (Color(0xFF8E44AD), Color(0xFF4A2C82)),
    (Color(0xFF00B8A9), Color(0xFF2EA05A)),
    (Color(0xFFE6963C), Color(0xFFB7791F)),
  ];

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: size,
        height: size,
        child: cover.isEmpty
            ? _gradientCover()
            : Stack(
                fit: StackFit.expand,
                children: [
                  _gradientCover(),
                  T4Image(cover,
                      width: size,
                      height: size,
                      cacheWidth: (size * 3).round()),
                ],
              ),
      ),
    );
  }

  Widget _gradientCover() {
    var hash = 0;
    for (final unit in title.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    final (a, b) = _gradients[hash % _gradients.length];
    final label = title.contains(' · ')
        ? title.split(' · ').last
        : title;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [a, b],
        ),
      ),
      child: Padding(
        padding: EdgeInsets.all(size * 0.09),
        child: Align(
          alignment: Alignment.bottomLeft,
          child: Text(
            label.isEmpty ? '歌单' : label,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white,
              fontSize: size * 0.17,
              fontWeight: FontWeight.w800,
              height: 1.15,
              shadows: const [
                Shadow(color: Color(0x66000000), blurRadius: 6),
              ],
            ),
          ),
        ),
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
                  LxCoverBox(cover: ref.cover, size: 120, title: ref.name),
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
                LxCoverBox(cover: ref.cover, size: 52, title: ref.name),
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

  bool get _needCharts => widget.section != 'playlists';
  bool get _needPlaylists => widget.section != 'charts';

  @override
  void initState() {
    super.initState();
    // 精选封面后台补齐后刷新本分区（首屏不等封面）
    LxChartService.onCuratedCoversFilled = () {
      if (mounted) unawaited(_load(force: true, onlyMissingCovers: true));
    };
    // 失败分区进页自动补拉（审计：推荐失败不补拉——旧实现
    // 任一分区成功就永不重试失败的那个）
    if (_missing(_data)) unawaited(_load());
  }

  bool _missing(_BrowseData data) =>
      (_needCharts && data.charts == null) ||
      (_needPlaylists && data.playlists == null);

  @override
  void didUpdateWidget(LxBrowseSections oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.platform != widget.platform ||
            oldWidget.category != widget.category ||
            oldWidget.section != widget.section) &&
        _missing(_data) &&
        !_data.loading) {
      unawaited(_load());
    }
  }

  /// 强制重拉当前平台（下拉刷新/分区重试）
  Future<void> reload() => _load(force: true);

  Future<void> _load(
      {bool force = false, bool onlyMissingCovers = false}) async {
    final data = _data;
    // 捕获本次平台/分类：加载中切平台，旧结果只进旧缓存格
    final platform = widget.platform;
    final category = widget.category;
    if (data.loading) return;
    if (!force && !_missing(data)) return;
    if (onlyMissingCovers &&
        !(data.charts?.any((r) => r.cover.isEmpty) ?? false) &&
        !(data.playlists?.any((r) => r.cover.isEmpty) ?? false)) {
      return;
    }
    data.loading = true;
    if (mounted) setState(() {});
    // 只拉当前展示的分区，两分区独立成败互不连累
    await Future.wait([
      if (_needCharts && (force || data.charts == null))
        () async {
          try {
            data
              ..charts = await LxChartService.fetchCharts(platform)
              ..chartsError = '';
          } catch (e) {
            data.chartsError = '排行榜加载失败：$e';
          }
        }(),
      if (_needPlaylists && (force || data.playlists == null))
        () async {
          try {
            data
              ..playlists = await LxChartService.fetchRecommendPlaylists(
                  platform,
                  category: category)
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
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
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
