import 'dart:async';

import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/cast/cast_service.dart';
import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/py_plugin/py_worker_client.dart';
import 'package:ds_player/services/qjs_plugin/node_engine_client.dart'
    show reviveNodeEngine, shutdownNodeEngine;
import 'package:ds_player/utils/data_guard.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState, WidgetsBinding;
import 'package:get/get.dart';

/// 应用退出清算链（2026-10-16 用户诉求「PC 端退出有大问题」根修）。
///
/// 旧行为：PC 点窗口 X 直接退进程，node/服务/py worker 等子进程全成
/// 孤儿继续占端口——下次启动 spawn 撞 EADDRINUSE，或对网关端口造成
/// 持续占用。本链在退出前主动停掉全部子进程与后台消费者。
///
/// 调用方：①Windows 托盘退出 / 关闭窗口不藏托盘时（desktop_tray.dart）；
/// ②睡眠定时器定时退出（sleep_timer.dart）；③Android 双击返回退出
/// （shell_page._onBackInvoked）。前两者清算后 exit(0) 真退进程；
/// Android 的 SystemNavigator.pop 只是退后台、进程不死，用户重开
/// 时必须复活（[armReviveOnResume]），否则清算链幂等标记与 Node
/// permanent 标记让网关/服务/Node 兜底在本进程永久死亡
/// （审计严重项）。
///
/// 幂等（首个调用者执行清算，后续直接返回）；整体超时硬上限——任一
/// 服务卡死不能挂住退出（残留交给下次启动的孤儿收养/端口自愈兜底）。
abstract final class AppShutdown {
  static bool _started = false;
  static AppLifecycleListener? _reviveListener;

  /// Android 双击退出退后台后武装复活：回前台时重置清算幂等
  /// 标记、复活 Node 兜底、重启本地网关（其 start 内含服务/
  /// 插件 autoStart）。若 pop 未真正退后台（仍在前台），立即
  /// 复活，不留半死状态。
  static void armReviveOnResume() {
    if (WidgetsBinding.instance.lifecycleState ==
        AppLifecycleState.resumed) {
      _revive();
      return;
    }
    _reviveListener?.dispose();
    _reviveListener = AppLifecycleListener(
      onResume: () {
        _reviveListener?.dispose();
        _reviveListener = null;
        _revive();
      },
    );
  }

  static void _revive() {
    if (!_started) return;
    _started = false;
    // 音乐正在播放恢复：清算清了队列留快照，回前台把底部条恢复回来
    if (Get.isRegistered<MusicController>()) {
      MusicController.to.restoreAfterRevive();
    }
    reviveNodeEngine();
    unawaited(LocalGateway.instance.start());
    debugPrint('[shutdown] 回前台复活：清算链/Node/网关已重置');
  }

  /// 执行完整清算；[timeout] 到点即放行调用方继续退出流程
  static Future<void> run({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (_started) return;
    _started = true;
    try {
      await _cleanup().timeout(timeout);
    } on TimeoutException {
      debugPrint('[shutdown] 清算超时（${timeout.inSeconds}s），放行退出');
    } catch (e) {
      debugPrint('[shutdown] 清算异常：$e');
    }
  }

  /// 顺序：先消费者（音乐/投屏）后生产者（网关/服务/插件/worker），
  /// 最后快照与落盘。每步独立容错，单点失败不阻断其余清算
  static Future<void> _cleanup() async {
    Future<void> guard(String tag, Future<void> Function() action) async {
      try {
        await action();
      } catch (e) {
        debugPrint('[shutdown] $tag 清算失败：$e');
      }
    }

    // 音乐停播清队列（Pro 音乐消费者先停）
    if (Get.isRegistered<MusicController>()) {
      await guard('music', () => MusicController.to.stopAndClear(keepSnapshot: true));
    }
    // DLNA 投屏断开（释放 SSDP 与设备连接，避免局域网残留控制点）
    if (Get.isRegistered<CastService>()) {
      await guard('cast', CastService.to.disconnect);
    }
    // 本地网关（关 HTTP server + 媒体代理 isolate；内含非 keepAlive 服务停杀）
    await guard('gateway', LocalGateway.instance.stop);
    // 服务全停：桌面退出语义 = 跟 app 共存，keepAlive 一并停；
    // 这是「退出后端口空」的关键一步（drpyS 等 node 服务在此被 SIGTERM→SIGKILL）
    await guard('services', ServiceManager.stopAll);
    await guard('plugins', BinaryPluginManager.stopAll);
    // PC py worker 常驻进程（Android 上为 no-op）
    await guard('py-worker', PyWorkerClient.shutdown);
    // Node 兜底 :node 子进程（未启动/桌面为 no-op）
    await guard('node-engine', shutdownNodeEngine);
    // 启动守卫残留标记清零（2.1.19）：正常退出不是崩溃，首页拉取中途
    // 退出留下的标记不能带到下次启动——否则下次启动误判「上次死在该源」。
    // 必须在快照前清（清完的值才进快照与落盘）
    await guard('bootguard', () async {
      Pref.bootGuardSiteKey = null;
    });
    // L1 快照拍 + 排空（exit 绕过退后台拍点，不排空丢最后一个节流窗口的写入）
    await guard('snapshot', () async {
      DataGuard.snapshotAll();
      await DataGuard.flushAll();
    });
    // hive 落盘压缩
    await guard('storage', GStorage.compact);
  }
}
