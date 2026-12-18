package com.dsplayer.ds_player

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent

/**
 * 后台灵动岛无障碍服务（xu 2026-12-18 真机实锤：普通悬浮窗
 * TYPE_APPLICATION_OVERLAY 层级在状态栏之下，胶囊贴进状态栏黑区后
 * 点胶囊本身触摸被系统状态栏吃掉、只有点胶囊下边透明区才有效）。
 * 本服务只做一件事：提供 TYPE_ACCESSIBILITY_OVERLAY 窗口层级，
 * 让灵动岛盖在状态栏之上、点胶囊本身就能展开。配置
 * canRetrieveWindowContent=false，不读屏幕内容、不监听操作，
 * 事件回调全部空转。未开启时岛回落普通悬浮窗（样式照旧，
 * 点胶囊下边一带展开）。
 */
class IslandAccessibilityService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        IslandOverlay.onAccessibilityConnected(this)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // 只借窗口层级画岛，不读事件内容
    }

    override fun onInterrupt() {
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        IslandOverlay.onAccessibilityDisconnected(this)
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        IslandOverlay.onAccessibilityDisconnected(this)
        super.onDestroy()
    }
}
