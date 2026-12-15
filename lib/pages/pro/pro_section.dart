import 'package:flutter/foundation.dart' show ValueNotifier;

/// CMplayer Pro 顶层分区状态（xu 2026-12-15 定底栏状态机）：
/// -1=主页门户 0=影视 1=音乐 2=书籍。打开默认主页，下边
/// 影视/音乐/书籍/主页四钮；点分区进分区，下边变该分区菜单
/// + 主页（永远最右）；点主页回门户。顶部三菜单已取消。
///
/// 独立小文件持有，避免 shell_page 与 pro_shell_page 循环 import：
/// ProShellPage 与各分区底栏写，ShellPage 读（返回键分层——在
/// 分区按返回先回主页门户，主页再按才是双击退出）、音乐悬浮
/// 宿主读（音乐分区内迷你条、分区外贴边圆钮）。
abstract final class ProSection {
  static const int home = -1;
  static const int film = 0;
  static const int music = 1;
  static const int book = 2;

  static final ValueNotifier<int> current = ValueNotifier<int>(home);

  static void goHome() => current.value = home;
}
