package com.n1g31.z3nf113

import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Wrapper that prevents double-reply on MethodChannel.Result.
 *
 * Fixes issue #51: `IllegalStateException: Reply already submitted` crash.
 * Some handlers have multiple execution paths (success / failure / timeout /
 * Shizuku callback + onActivityResult and other async callbacks) that may call
 * success/error twice on the same [MethodChannel.Result]. The second call
 * throws IllegalStateException and crashes the app.
 *
 * This extension returns a proxy Result that only allows the first reply;
 * subsequent success/error/notImplemented calls are silently ignored.
 * Every method-call handler's result should be wrapped with [replyOnce].
 */
fun MethodChannel.Result.replyOnce(): MethodChannel.Result {
    val replied = AtomicBoolean(false)
    return object : MethodChannel.Result {
        override fun success(res: Any?) {
            if (replied.compareAndSet(false, true)) {
                this@replyOnce.success(res)
            }
        }

        override fun error(code: String, msg: String?, details: Any?) {
            if (replied.compareAndSet(false, true)) {
                this@replyOnce.error(code, msg, details)
            }
        }

        override fun notImplemented() {
            if (replied.compareAndSet(false, true)) {
                this@replyOnce.notImplemented()
            }
        }
    }
}
