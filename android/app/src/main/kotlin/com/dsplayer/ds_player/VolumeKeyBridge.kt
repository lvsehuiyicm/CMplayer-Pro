package com.dsplayer.ds_player

import android.view.KeyEvent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// 音量键翻页桥（channel dsplayer/volume_keys，Pro 0.0.24）：
/// 阅读页开启时 MainActivity.dispatchKeyEvent 拦截音量上下键，
/// 不再调系统音量，改发 Dart onVolumeKey(dir) 翻页；
/// 关闭/离开阅读页即恢复系统音量键。
object VolumeKeyBridge {
    @Volatile
    var enabled: Boolean = false
        private set

    private var channel: MethodChannel? = null

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "dsplayer/volume_keys").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "setEnabled" -> {
                        enabled = call.argument<Boolean>("enabled") == true
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    /// true = 已消费（翻页），MainActivity 不再往下派发
    fun dispatch(event: KeyEvent): Boolean {
        if (!enabled) return false
        val dir = when (event.keyCode) {
            KeyEvent.KEYCODE_VOLUME_DOWN -> 1
            KeyEvent.KEYCODE_VOLUME_UP -> -1
            else -> return false
        }
        if (event.action == KeyEvent.ACTION_DOWN) {
            channel?.invokeMethod("onVolumeKey", dir)
        }
        return true
    }
}
