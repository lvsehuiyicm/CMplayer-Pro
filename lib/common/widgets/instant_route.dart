import 'package:material_ui/material_ui.dart';

/// 无过渡动画推入页面（xu 2026-12-15：点设置感觉卡顿、
/// 有过渡动画）：零时长路由，点下同帧就到新页面，
/// 不走默认 cupertino 滑入。返回同样无动画。
Future<void> pushInstant(BuildContext context, Widget page) {
  return Navigator.of(context).push(
    PageRouteBuilder<void>(
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (context, animation, secondaryAnimation) => page,
    ),
  );
}
