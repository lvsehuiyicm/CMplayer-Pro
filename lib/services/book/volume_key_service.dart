import 'dart:async' show unawaited;

import 'package:flutter/services.dart' show MethodChannel;

/// 音量键翻页（Pro 0.0.24）：当前阅读页注册翻页回调并按设置
/// 开关原生拦截；离开阅读页注销恢复系统音量键。
/// 原版阅读与 txt 阅读共用，同一时刻只一个活回调。
abstract final class VolumeKeyService {
  static const _channel = MethodChannel('dsplayer/volume_keys');
  static void Function(int dir)? _handler;
  static bool _channelReady = false;

  static void register(void Function(int dir) handler,
      {required bool enabled}) {
    _handler = handler;
    if (!_channelReady) {
      _channelReady = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onVolumeKey') {
          final dir = (call.arguments as num?)?.toInt() ?? 0;
          if (dir != 0) _handler?.call(dir);
        }
      });
    }
    unawaited(_setEnabled(enabled));
  }

  static void setEnabled(bool enabled) => unawaited(_setEnabled(enabled));

  static Future<void> _setEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setEnabled', {'enabled': enabled});
    } catch (_) {
      // 非 Android/桥未注册：音量键保持系统行为
    }
  }

  static void unregister(void Function(int dir) handler) {
    if (!identical(_handler, handler)) return;
    _handler = null;
    unawaited(_setEnabled(false));
  }
}
