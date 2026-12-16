package com.dsplayer.ds_player

import android.app.Activity
import com.dsplayer.ds_player.node.NodeEngineBridge
import java.io.File

/**
 * 插件/服务进程统一清算（单点入口，MainActivity.onDestroy 调用）。
 *
 * 清算面按「进程形态」划分，不按插件点名——新增插件自动被覆盖：
 * 1. bind 会话类（py 引擎，Stage 5d 起内置 :py 进程）：PyPluginBridge.shutdown
 *    解绑 + stopService → 服务端 onUnbind stopSelf → onDestroy killProcess 自灭
 * 2. 服务子进程类（node24/php/mediaProxy 及未来一切 ServiceManager 拉起的
 *    服务，含市场 type=server 条目）：files/services 下以 .pid 结尾的文件
 *    目录全扫（不点名服务类型），cmdline 含本宿主包名才杀——宿主 spawn
 *    的二进制/脚本路径必含包名段，他进程 cmdline 不会含，防 pid 复用
 *    误杀同时天然全量
 *
 * 无进程形态的插件（mpv/qjs/ffmpeg/ijk 纯 so 载体、agent 资源壳、bundle
 * 安装器）随宿主进程消灭，无需注册。运行期优雅停止走 Dart 侧
 * BinaryPluginManager/ServiceManager.stopAll（退出按钮路径），本入口是
 * Activity 销毁时的原生兜底，两者互补。
 */
object PluginShutdown {

    fun shutdownAll(act: Activity) {
        // 1. bind 会话类（py）：解绑 + stopService（started 状态必须显式清）
        PyPluginBridge.shutdown(act)
        // 1b. bind 会话类（Node 兜底 :node）：解绑即服务端自杀整进程
        NodeEngineBridge.shutdown(act)

        // 2. 服务子进程全量清杀：pid 目录扫描 + cmdline 含本宿主包名校验
        try {
            val hostPkg = act.packageName
            File(act.filesDir, "services")
                .listFiles { f -> f.name.endsWith(".pid") }
                ?.forEach { f ->
                    val pid = f.readText().trim().toIntOrNull() ?: return@forEach
                    val cmd = runCatching {
                        File("/proc/$pid/cmdline").readText().trimEnd('\u0000')
                    }.getOrNull() ?: return@forEach
                    if (cmd.contains(hostPkg)) {
                        android.os.Process.killProcess(pid)
                    }
                }
        } catch (_: Exception) {
        }

    }
}
