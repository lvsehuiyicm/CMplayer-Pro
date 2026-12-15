import 'package:get/get.dart' show Get;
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

/// 无过渡动画推入页面（无 context 版）：音乐/书籍里所有页面都走
/// 这里，点下同帧打开，不滑入（xu 2026-12-15：点音源管理
/// 也有过渡动画、不丝滑，全部去掉）。getx fork 无 Get.to，
/// 用 Get.context 走 Navigator；name 写进 RouteSettings，
/// 路由观察者（悬浮条避让/播放页判断）照常认命名路由。
Future<T?> goInstant<T>(Widget Function() page, {String? name}) {
  final context = Get.context;
  if (context == null) return Future<T?>.value();
  return Navigator.of(context).push<T>(
    PageRouteBuilder<T>(
      settings: RouteSettings(name: name),
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (context, animation, secondaryAnimation) => page(),
    ),
  );
}
