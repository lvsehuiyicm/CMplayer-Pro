package com.dsplayer.ds_player.node

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.util.Log
import io.github.jackwener.dsh.engine.NodeRuntime
import java.io.File

/**
 * :node 子进程 Service（Node 兜底引擎）：进程内常驻一个 Node
 * （libnode.so 经 libdshengine.so 的 JNI 启动器 node::Start 拉起，
 * 跑 assets/node/spider_bridge.mjs 桥接脚本）。
 *
 * 为什么独立进程：node::Start 同一进程只能调用一次且阻塞到事件
 * 循环退出，源 JS 崩溃/卡死也不能带崩壳子——与 :qjs/:py 同理。
 * 主进程 Dart 经 127.0.0.1 TCP 与桥接脚本通信，本 Service 只负责
 * 加载 so、起线程、把 Node 的 stdout/stderr 管道落日志；协议不经
 * Binder，故 onBind 只返回空 Binder 占位（bind 拉起避免后台
 * startService 限制，解绑即 onDestroy 自杀整进程）。
 *
 * so 加载顺序：libc++_shared.so（jniLibs 现有那份，nativeLibraryDir）
 * → libnode.so → libdshengine.so（后两者在 appSupport/node24/，
 * Dart 首次使用时从 assets/node/node24.zip 解压）。DT_NEEDED 按
 * soname 命中已加载库，不依赖搜索路径。
 */
class NodeEngineService : Service() {

    companion object {
        private const val TAG = "NodeEngine"
        const val EXTRA_LIB_DIR = "libDir"
        const val EXTRA_SCRIPT_PATH = "scriptPath"
        const val EXTRA_PORT = "port"
        const val EXTRA_TOKEN = "token"
        const val EXTRA_WORK_DIR = "workDir"
    }

    @Volatile
    private var started = false

    @Volatile
    private var runningPort = 0

    @Volatile
    private var runningToken = ""

    override fun onBind(intent: Intent?): IBinder {
        Log.i(TAG, "onBind pid=${android.os.Process.myPid()}")
        if (intent != null) startNode(intent)
        return android.os.Binder()
    }

    override fun onDestroy() {
        Log.i(TAG, "onDestroy pid=${android.os.Process.myPid()}")
        super.onDestroy()
        // Node 线程无法优雅中断（同步 JS 可能正卡在 native 里），
        // 整进程自杀是唯一干净收口；下次需要时重新 bind 拉新进程
        android.os.Process.killProcess(android.os.Process.myPid())
    }

    @Synchronized
    private fun startNode(intent: Intent) {
        if (started) {
            // 残留旧进程（主进程被杀后绑定未清干净等）带着旧端口/
            // token，新 bind 的参数它执行不了（nativeStart 只能调
            // 一次）：写错误文件让 Dart 快速失败，自杀后下次重试
            // 拉新进程，而不是让 Dart 对着新端口轮询满 60s
            val port = intent.getIntExtra(EXTRA_PORT, 0)
            val token = intent.getStringExtra(EXTRA_TOKEN) ?: ""
            if (port != runningPort || token != runningToken) {
                val workDir = intent.getStringExtra(EXTRA_WORK_DIR) ?: ""
                runCatching {
                    File(workDir, "node-error-$port.txt")
                        .writeText("stale node process, retry")
                }
                android.os.Process.killProcess(android.os.Process.myPid())
            }
            return
        }
        started = true
        runningPort = intent.getIntExtra(EXTRA_PORT, 0)
        runningToken = intent.getStringExtra(EXTRA_TOKEN) ?: ""
        val libDir = intent.getStringExtra(EXTRA_LIB_DIR) ?: ""
        val scriptPath = intent.getStringExtra(EXTRA_SCRIPT_PATH) ?: ""
        val port = intent.getIntExtra(EXTRA_PORT, 0)
        val token = intent.getStringExtra(EXTRA_TOKEN) ?: ""
        val workDir = intent.getStringExtra(EXTRA_WORK_DIR) ?: libDir
        Thread({
            try {
                val nativeLibDir = applicationInfo.nativeLibraryDir
                System.load("$nativeLibDir/libc++_shared.so")
                System.load("$libDir/libnode.so")
                System.load("$libDir/libdshengine.so")
                val outPipe = ParcelFileDescriptor.createPipe()
                val errPipe = ParcelFileDescriptor.createPipe()
                drainPipe(outPipe[0], workDir, "stdout")
                drainPipe(errPipe[0], workDir, "stderr")
                Log.i(TAG, "nativeStart script=$scriptPath port=$port")
                val code = NodeRuntime.nativeStart(
                    arrayOf(scriptPath, port.toString(), token),
                    -1,
                    outPipe[1].fd,
                    errPipe[1].fd,
                )
                Log.i(TAG, "nativeStart returned $code")
            } catch (t: Throwable) {
                Log.e(TAG, "node start failed", t)
                // 失败原因落文件，Dart 侧轮询就绪时读到立即报不可用，
                // 不等满 60s 超时
                runCatching {
                    File(workDir, "node-error-$port.txt")
                        .writeText("${t.javaClass.simpleName}: ${t.message}")
                }
            } finally {
                // Node 退出（空闲自退/脚本 shutdown/启动失败）即整
                // 进程结束：nativeStart 不能再调第二次，留着进程
                // 只会让下次 bind 拿到僵尸服务
                android.os.Process.killProcess(android.os.Process.myPid())
            }
        }, "node-engine").apply { isDaemon = true }.start()
    }

    /// Node stdout/stderr 管道 → Logcat + workDir/node.log（256KB
    /// 滚动截断）。桥接脚本的业务日志走 socket 回 Dart，这里只有
    /// Node 本体警告/崩溃输出与桥接脚本的 [node-bridge] 行。
    private fun drainPipe(readEnd: ParcelFileDescriptor, workDir: String, tag: String) {
        Thread({
            try {
                ParcelFileDescriptor.AutoCloseInputStream(readEnd)
                    .bufferedReader()
                    .forEachLine { line ->
                        Log.i(TAG, "[$tag] $line")
                        runCatching {
                            val logFile = File(workDir, "node.log")
                            if (logFile.exists() && logFile.length() > 256 * 1024) {
                                logFile.writeText("")
                            }
                            logFile.appendText("[$tag] $line\n")
                        }
                    }
            } catch (t: Throwable) {
                Log.w(TAG, "drain $tag ended: $t")
            }
        }, "node-$tag").apply { isDaemon = true }.start()
    }
}
