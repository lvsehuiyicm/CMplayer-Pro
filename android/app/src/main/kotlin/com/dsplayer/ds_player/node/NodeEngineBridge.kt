package com.dsplayer.ds_player.node

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.util.Log
import io.flutter.plugin.common.MethodChannel

/**
 * 主进程 ↔ :node 子进程的 Kotlin 桥：只管 bind 拉起/解绑停止，
 * 业务协议是 Dart 与桥接脚本之间的 TCP JSON-lines，不经 Binder。
 *
 * bind 而非 startService：后台触发（网关 proxy 等）时 startService
 * 在 O+ 会抛 IllegalStateException，bindService + BIND_AUTO_CREATE
 * 无此限制（:qjs/:py 同款）。BIND_NOT_FOREGROUND 防绑定把子进程
 * 抬进前台调度类与 UI 抢核（py 实锤）。
 *
 * 连接状态放 companion 静态：PluginShutdown 在 Activity 销毁时
 * 无实例引用也要能解绑清算（PyPluginBridge.shutdown 同款）。
 */
class NodeEngineBridge(private val context: Context) {

    companion object {
        private const val TAG = "NodeEngineBridge"
        const val CHANNEL = "com.dsplayer/node_engine"

        private var connection: ServiceConnection? = null
        private var boundKey: String? = null
        val lock = Any()

        /// Activity 销毁清算：解绑 + stopService，服务端 onDestroy
        /// 自杀整进程。未绑定为 no-op。与 ensure 同锁，防
        /// shutdown/ensure 并发时 connection 状态交错留孤儿绑定。
        fun shutdown(context: Context) = synchronized(lock) { shutdownLocked(context) }

        private fun shutdownLocked(context: Context) {
            val conn = connection
            connection = null
            boundKey = null
            if (conn != null) {
                runCatching { context.unbindService(conn) }
            }
            runCatching {
                context.stopService(Intent(context, NodeEngineService::class.java))
            }
        }
    }

    fun attach(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "ensure" -> {
                    val args = call.arguments as? Map<*, *>
                    result.success(ensure(args))
                }
                "stop" -> {
                    shutdown(context)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    /// 确保 :node 进程已按给定参数 bind 拉起。参数（端口/token）
    /// 变了说明 Dart 要新进程：先解绑旧的（旧进程 onDestroy 自杀）
    /// 再 bind 新的。就绪性由 Dart 侧 socket hello 轮询判定，
    /// 这里只报 bind 是否发起成功。
    private fun ensure(args: Map<*, *>?): String = synchronized(lock) { ensureLocked(args) }

    private fun ensureLocked(args: Map<*, *>?): String {
        val libDir = args?.get("libDir") as? String ?: ""
        val scriptPath = args?.get("scriptPath") as? String ?: ""
        val port = (args?.get("port") as? Number)?.toInt() ?: 0
        val token = args?.get("token") as? String ?: ""
        val workDir = args?.get("workDir") as? String ?: libDir
        if (libDir.isEmpty() || scriptPath.isEmpty() || port <= 0) {
            return """{"success":false,"error":"ensure 参数不完整"}"""
        }
        val key = "$port:$token"
        if (connection != null && boundKey == key) {
            return """{"success":true,"reused":true}"""
        }
        if (connection != null) shutdownLocked(context)
        val intent = Intent(context, NodeEngineService::class.java).apply {
            putExtra(NodeEngineService.EXTRA_LIB_DIR, libDir)
            putExtra(NodeEngineService.EXTRA_SCRIPT_PATH, scriptPath)
            putExtra(NodeEngineService.EXTRA_PORT, port)
            putExtra(NodeEngineService.EXTRA_TOKEN, token)
            putExtra(NodeEngineService.EXTRA_WORK_DIR, workDir)
        }
        val conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                Log.i(TAG, "onServiceConnected")
                runCatching {
                    binder?.linkToDeath({
                        Log.w(TAG, "node process died (DeathRecipient)")
                        if (connection === this) {
                            connection = null
                            boundKey = null
                        }
                    }, 0)
                }
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                Log.w(TAG, "onServiceDisconnected")
                if (connection === this) {
                    connection = null
                    boundKey = null
                }
            }
        }
        val ok = try {
            context.bindService(
                intent,
                conn,
                Context.BIND_AUTO_CREATE or Context.BIND_NOT_FOREGROUND,
            )
        } catch (t: Throwable) {
            Log.e(TAG, "bindService failed", t)
            false
        }
        Log.i(TAG, "bindService → $ok port=$port")
        if (!ok) return """{"success":false,"error":"bind failed"}"""
        connection = conn
        boundKey = key
        return """{"success":true}"""
    }
}
