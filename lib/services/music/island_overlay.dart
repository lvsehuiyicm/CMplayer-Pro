import 'package:flutter/services.dart';

/// 后台灵动岛原生悬浮窗桥：退后台顶部摄像头处黑胶囊（左小封面右声波），点按展开占满宽度大卡片
/// （封面/歌名歌手/进度/应用图标/上一首/暂停播放/下一首/收藏/右上角关闭），再点收回胶囊，
/// 拖动吸附。原生侧 IslandOverlay.kt；全部调用吞异常（桌面
/// MissingPluginException / 未授权静默——调用方无需判平台）。
abstract final class IslandOverlay {
  static const _ch = MethodChannel('com.dsplayer/island');

  /// 大卡片控制动作回调（prev/play/next/fav/open/close），MusicController 装配；
  /// open = 点卡片非按钮区/应用图标打开应用进正在播放页
  static void Function(String action)? onAction;
  static bool _handlerReady = false;

  static void ensureActionHandler() {
    if (_handlerReady) return;
    _handlerReady = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'action') {
        onAction?.call(call.arguments as String? ?? '');
      }
      return null;
    });
  }

  static Future<bool> isPermissionGranted() async {
    try {
      return await _ch.invokeMethod<bool>('isPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 跳系统「显示在其他应用上层」授权页（授权结果不回调，重开开关时再探测）
  static Future<void> requestPermission() async {
    try {
      await _ch.invokeMethod('requestPermission');
    } catch (_) {}
  }

  /// 灵动岛无障碍服务是否已开启：普通悬浮窗层级在状态栏之下，
  /// 点胶囊本身触摸被状态栏吃掉；无障碍悬浮层盖在状态栏之上，
  /// 点胶囊本身才能展开（服务只借层级画岛，不读屏幕内容）
  static Future<bool> isAccessibilityEnabled() async {
    try {
      return await _ch.invokeMethod<bool>('isAccessibilityEnabled') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 跳系统无障碍设置页开启灵动岛服务
  static Future<void> requestAccessibility() async {
    try {
      await _ch.invokeMethod('requestAccessibility');
    } catch (_) {}
  }

  static Map<String, Object?> _args({
    required String title,
    required String artist,
    String? cover,
    String? localPath,
    required bool playing,
    required bool fav,
    required int posMs,
    required int durMs,
  }) =>
      {
        'title': title,
        'artist': artist,
        'cover': cover,
        // 本地歌文件路径：原生侧抽内嵌封面/标题/歌手/时长元数据
        // （本地轨 cover 为 null、title 是文件名样子、起播时长为 0）
        'localPath': localPath,
        'playing': playing,
        'fav': fav,
        'posMs': posMs,
        'durMs': durMs,
      };

  /// 退后台呈现（已显示则仅更新内容）
  static Future<void> show({
    required String title,
    required String artist,
    String? cover,
    String? localPath,
    required bool playing,
    required bool fav,
    required int posMs,
    required int durMs,
  }) async {
    try {
      await _ch.invokeMethod(
        'show',
        _args(
          title: title,
          artist: artist,
          cover: cover,
          localPath: localPath,
          playing: playing,
          fav: fav,
          posMs: posMs,
          durMs: durMs,
        ),
      );
    } catch (_) {}
  }

  /// 曲目/播放态/进度跟随（未显示时原生侧 no-op）
  static Future<void> update({
    required String title,
    required String artist,
    String? cover,
    String? localPath,
    required bool playing,
    required bool fav,
    required int posMs,
    required int durMs,
  }) async {
    try {
      await _ch.invokeMethod(
        'update',
        _args(
          title: title,
          artist: artist,
          cover: cover,
          localPath: localPath,
          playing: playing,
          fav: fav,
          posMs: posMs,
          durMs: durMs,
        ),
      );
    } catch (_) {}
  }

  /// 回前台/清队列收岛
  static Future<void> hide() async {
    try {
      await _ch.invokeMethod('hide');
    } catch (_) {}
  }
}
