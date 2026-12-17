package com.lucasjosino.on_audio_query

import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Z3nF113 fork patch (issue #95): duplicate-reply guard wrapper.
 *
 * Upstream has several paths that reply twice to the same Result (no return after error in the no-permission branch,
 * no return after success(false) for an empty scan path, permission callback reading a result overwritten by a newer request),
 * and the second reply throws IllegalStateException: Reply already submitted, crashing the app.
 * This proxy only lets the first reply through; later success/error/notImplemented calls are silently ignored.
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