package com.dsplayer.ds_player

import android.app.Activity
import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/// 查词桥（channel dsplayer/dictionary）：阅读选字 → 外部词典。
/// 顺序：欧路词典（已知包名逐个试）→ 系统 ACTION_PROCESS_TEXT
/// 选择器 → ACTION_SEND 分享兜底。返回命中的方式名，null = 都没成
/// （Dart 侧回落复制到剪贴板）。
object DictionaryBridge {
    // 欧路词典常见包名（国内版/国际版/专业版）
    private val eudictPackages = listOf(
        "com.eusoft.eudic",
        "com.eusoft.ting.en",
        "com.qianyan.eudic",
    )

    fun register(activity: Activity, messenger: BinaryMessenger) {
        MethodChannel(messenger, "dsplayer/dictionary")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "lookup" -> {
                        val text = call.argument<String>("text")?.trim() ?: ""
                        if (text.isEmpty()) {
                            result.success(null)
                        } else {
                            result.success(lookup(activity, text))
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun lookup(activity: Activity, text: String): String? {
        // 1) 欧路词典：ACTION_PROCESS_TEXT 定向包名 + SEARCH 兜底
        for (pkg in eudictPackages) {
            try {
                val intent = Intent(Intent.ACTION_PROCESS_TEXT).apply {
                    type = "text/plain"
                    setPackage(pkg)
                    putExtra(Intent.EXTRA_PROCESS_TEXT, text)
                    putExtra(Intent.EXTRA_PROCESS_TEXT_READONLY, true)
                }
                if (intent.resolveActivity(activity.packageManager) != null) {
                    activity.startActivity(intent)
                    return "eudict"
                }
            } catch (_: Exception) {
            }
            try {
                val intent = Intent(Intent.ACTION_SEARCH).apply {
                    setPackage(pkg)
                    putExtra("query", text)
                }
                if (intent.resolveActivity(activity.packageManager) != null) {
                    activity.startActivity(intent)
                    return "eudict"
                }
            } catch (_: Exception) {
            }
        }
        // 2) 系统查词选择器（装了的词典/翻译都会出现）
        try {
            val intent = Intent(Intent.ACTION_PROCESS_TEXT).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_PROCESS_TEXT, text)
                putExtra(Intent.EXTRA_PROCESS_TEXT_READONLY, true)
            }
            if (intent.resolveActivity(activity.packageManager) != null) {
                activity.startActivity(
                    Intent.createChooser(intent, "查词：$text")
                )
                return "processText"
            }
        } catch (_: Exception) {
        }
        // 3) 分享兜底
        return try {
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
            }
            activity.startActivity(Intent.createChooser(intent, "查词：$text"))
            "share"
        } catch (_: Exception) {
            null
        }
    }
}
