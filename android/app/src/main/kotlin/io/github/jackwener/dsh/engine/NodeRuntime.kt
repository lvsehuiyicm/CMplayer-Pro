package io.github.jackwener.dsh.engine

/**
 * libdshengine.so 的 JNI 入口声明。包名/类名/方法名必须与 so 导出
 * 符号 `Java_io_github_jackwener_dsh_engine_NodeRuntime_nativeStart`
 * 逐字一致，改名即 UnsatisfiedLinkError。
 *
 * 签名由反汇编核实（2026-12-16，llvm-objdump 读 nativeStart）：
 * - [args] 为 node 参数表，native 侧自动在前面补 argv[0]="node"，
 *   故传 [脚本路径, 业务参数...]；
 * - [stdinFd]/[stdoutFd]/[stderrFd] 为要 dup2 到 0/1/2 的 fd，
 *   传 -1 表示不重定向（stdin 的判定是 fd>=1，stdout/stderr 是
 *   fd>=0 且不等于目标 fd）；
 * - 返回 node::Start 的退出码；同一进程第二次调用直接返回 -1
 *   （Node 进程内只能启动一次，调用方必须独立子进程承载）。
 * 本方法阻塞到 Node 事件循环退出，必须在专用线程调用。
 */
object NodeRuntime {
    external fun nativeStart(
        args: Array<String>,
        stdinFd: Int,
        stdoutFd: Int,
        stderrFd: Int,
    ): Int
}
