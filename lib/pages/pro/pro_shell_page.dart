import 'package:ds_player/common/widgets/lazy_indexed_stack.dart';
import 'package:ds_player/pages/book/book_explore_page.dart';
import 'package:ds_player/pages/book/book_mine_page.dart';
import 'package:ds_player/pages/music/music_library_page.dart';
import 'package:ds_player/pages/music/music_playlist_page.dart';
import 'package:ds_player/pages/music/music_recommend_page.dart';
import 'package:ds_player/pages/pro/pro_section.dart';
import 'package:ds_player/pages/shelf/shelf_page.dart';
import 'package:ds_player/pages/shell/shell_page.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:material_ui/material_ui.dart';

/// CMplayer Pro 顶层壳（xu 2026-12-15 定底栏状态机，顶部三
/// 菜单取消）：打开默认主页门户，下边影视/音乐/书籍/主页四钮
/// （主页永远最右）；点分区进分区，下边变该分区菜单 + 主页
/// （影视的底栏在 ShellPage 内自带、末尾加主页钮；音乐
/// 推荐/歌单/本地/主页，设置走推荐页右上齿轮；书籍
/// 书架/发现/设置/主页（搜索在书架筛选行末尾））；点主页回
/// 门户，下边变回四钮。各分区常驻保活，经主页来回不丢状态。
///
/// 返回键：在分区按返回先回主页门户，主页再按双击退出
/// （ShellPage._onBackInvoked 读 [ProSection.current] 分层）。
class ProShellPage extends StatefulWidget {
  const ProShellPage({super.key});

  @override
  State<ProShellPage> createState() => _ProShellPageState();
}

class _ProShellPageState extends State<ProShellPage> {
  @override
  void initState() {
    super.initState();
    ProSection.current.addListener(_onSectionChanged);
  }

  @override
  void dispose() {
    ProSection.current.removeListener(_onSectionChanged);
    super.dispose();
  }

  void _onSectionChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final section = ProSection.current.value;
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      // 顶部切换已取消，分区页自己吃状态栏高度（不再
      // removePadding，否则 AppBar/搜索框顶到状态栏）。
      body: LazyIndexedStack(
        index: section + 1,
        children: const [
          _HomePortal(),
          ShellPage(),
          _MusicSection(),
          _BookSection(),
        ],
      ),
    );
  }
}

/// 分区色（底栏选中变色，xu 2026-12-14）：影视绿/音乐蓝/书籍橙。
abstract final class _Accent {
  static const film = Color(0xFF2EA05A);
  static const music = Color(0xFF466EC8);
  static const book = Color(0xFFBE823C);
}

/// 主页门户：三个大入口卡片（与下边四钮同去向），下边
/// 影视/音乐/书籍/主页（主页选中）。
class _HomePortal extends StatelessWidget {
  const _HomePortal();

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).colorScheme.brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 28, 20, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'CMplayer Pro',
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w700,
                  color: isDark ? Colors.white : const Color(0xFF1C2430),
                ),
              ),
              const SizedBox(height: 24),
              const _PortalCard(
                label: '影视',
                subtitle: '首页 · 电视 · 我的',
                icon: Icons.movie_rounded,
                accent: _Accent.film,
                section: ProSection.film,
              ),
              const SizedBox(height: 16),
              const _PortalCard(
                label: '音乐',
                subtitle: '推荐 · 歌单 · 本地',
                icon: Icons.music_note_rounded,
                accent: _Accent.music,
                section: ProSection.music,
              ),
              const SizedBox(height: 16),
              const _PortalCard(
                label: '书籍',
                subtitle: '书架 · 发现 · 设置',
                icon: Icons.menu_book_rounded,
                accent: _Accent.book,
                section: ProSection.book,
              ),
            ],
          ),
        ),
      ),
      bottomNavigationBar: _proBarTheme(
        context,
        _Accent.film,
        NavigationBar(
          indicatorColor: _Accent.film.withValues(alpha: 0.18),
          selectedIndex: 3,
          onDestinationSelected: (i) {
            if (i < 3) ProSection.current.value = i;
          },
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.movie_outlined),
              selectedIcon: Icon(Icons.movie_rounded),
              label: '影视',
            ),
            NavigationDestination(
              icon: Icon(Icons.music_note_outlined),
              selectedIcon: Icon(Icons.music_note_rounded),
              label: '音乐',
            ),
            NavigationDestination(
              icon: Icon(Icons.menu_book_outlined),
              selectedIcon: Icon(Icons.menu_book_rounded),
              label: '书籍',
            ),
            NavigationDestination(
              icon: Icon(Icons.home_outlined),
              selectedIcon: Icon(Icons.home_rounded),
              label: '主页',
            ),
          ],
        ),
      ),
    );
  }
}

class _PortalCard extends StatelessWidget {
  final String label;
  final String subtitle;
  final IconData icon;
  final Color accent;
  final int section;

  const _PortalCard({
    required this.label,
    required this.subtitle,
    required this.icon,
    required this.accent,
    required this.section,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => ProSection.current.value = section,
        child: Container(
          height: 132,
          padding: const EdgeInsets.symmetric(horizontal: 24),
          decoration: BoxDecoration(
            color: accent,
            borderRadius: BorderRadius.circular(28),
          ),
          child: Row(
            children: [
              Icon(icon, size: 52, color: Colors.white),
              const SizedBox(width: 20),
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 34,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 14,
                      color: Colors.white.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ),
              const Spacer(),
              Icon(
                Icons.chevron_right_rounded,
                size: 32,
                color: Colors.white.withValues(alpha: 0.85),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 底栏选中变色（xu 2026-12-14）：选中图标+文字变分区色，
/// 未选灰色；影视底栏走主题色（theme_utils navigationBarTheme）。
Widget _proBarTheme(BuildContext context, Color accent, Widget child) {
  final isDark = Theme.of(context).colorScheme.brightness == Brightness.dark;
  final gray = isDark ? const Color(0xFF9AA0AA) : const Color(0xFF8C919B);
  return NavigationBarTheme(
    data: NavigationBarTheme.of(context).copyWith(
      iconTheme: WidgetStateProperty.resolveWith(
        (s) => IconThemeData(
          color: s.contains(WidgetState.selected) ? accent : gray,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (s) => TextStyle(
          fontSize: 12,
          fontWeight: s.contains(WidgetState.selected)
              ? FontWeight.w600
              : FontWeight.w400,
          color: s.contains(WidgetState.selected) ? accent : gray,
        ),
      ),
    ),
    child: child,
  );
}

/// 主页钮（各分区底栏最右，xu 2026-12-15）：点回主页门户。
const _homeDestination = NavigationDestination(
  icon: Icon(Icons.home_outlined),
  selectedIcon: Icon(Icons.home_rounded),
  label: '主页',
);

/// 音乐分区：下边 推荐/歌单/本地/主页（xu 2026-12-15）。
/// 设置（原「我的」四板块）走推荐页右上齿轮推入，不丢入口；
/// 收藏/历史在歌单页大卡。默认停在本地。
class _MusicSection extends StatefulWidget {
  const _MusicSection();

  @override
  State<_MusicSection> createState() => _MusicSectionState();
}

class _MusicSectionState extends State<_MusicSection> {
  int _tab = 2; // 默认本地

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        bottom: false,
        child: LazyIndexedStack(
          index: _tab,
          children: const [
            MusicRecommendPage(),
            MusicPlaylistPage(),
            MusicLibraryPage(initialTab: 1, embedded: true),
          ],
        ),
      ),
      bottomNavigationBar: _proBarTheme(
        context,
        _Accent.music,
        NavigationBar(
          indicatorColor: _Accent.music.withValues(alpha: 0.18),
          selectedIndex: _tab,
          onDestinationSelected: (i) {
            if (i == 3) {
              ProSection.goHome();
            } else {
              setState(() => _tab = i);
            }
          },
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.star_outline),
              selectedIcon: Icon(Icons.star_rounded),
              label: '推荐',
            ),
            NavigationDestination(
              icon: Icon(Icons.queue_music_outlined),
              selectedIcon: Icon(Icons.queue_music),
              label: '歌单',
            ),
            NavigationDestination(
              icon: Icon(Icons.folder_outlined),
              selectedIcon: Icon(Icons.folder_rounded),
              label: '本地',
            ),
            _homeDestination,
          ],
        ),
      ),
    );
  }
}

/// 书籍分区：下边 书架/发现/设置/主页（xu 2026-12-15，
/// 设置放发现后边，书源管理在设置页，阅读记录在书架；搜索入口
/// 在书架筛选行末尾）。
class _BookSection extends StatefulWidget {
  const _BookSection();

  @override
  State<_BookSection> createState() => _BookSectionState();
}

class _BookSectionState extends State<_BookSection> {
  int _tab = 0; // 默认书架

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppBackground.scaffoldColor,
      resizeToAvoidBottomInset: false,
      body: LazyIndexedStack(
        index: _tab,
        children: const [
          ShelfPage(),
          BookExplorePage(),
          BookMinePage(),
        ],
      ),
      bottomNavigationBar: _proBarTheme(
        context,
        _Accent.book,
        NavigationBar(
          indicatorColor: _Accent.book.withValues(alpha: 0.18),
          selectedIndex: _tab,
          onDestinationSelected: (i) {
            if (i == 3) {
              ProSection.goHome();
            } else {
              setState(() => _tab = i);
            }
          },
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.menu_book_outlined),
              selectedIcon: Icon(Icons.menu_book_rounded),
              label: '书架',
            ),
            NavigationDestination(
              icon: Icon(Icons.explore_outlined),
              selectedIcon: Icon(Icons.explore_rounded),
              label: '发现',
            ),
            NavigationDestination(
              icon: Icon(Icons.settings_outlined),
              selectedIcon: Icon(Icons.settings_rounded),
              label: '设置',
            ),
            _homeDestination,
          ],
        ),
      ),
    );
  }
}
