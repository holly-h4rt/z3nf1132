package com.n1g31.z3nf113

import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * In-app logcat reader.
 *
 * Since Android 4.1 an app can read its own log entries without READ_LOGS.
 * `logcat --pid=<pid>` limits the dump to this process, so no permission or
 * root is required. A few OEM builds refuse to execute `logcat` from an app;
 * in that case the caller receives `ok=false` and the Dart UI falls back to
 * the in-memory app log.
 */
object DebugLogcatBridge {
    private const val CHANNEL = "com.n1g31.z3nf113/debug_logcat"
    private const val TIMEOUT_MS = 5_000L

    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "z3nf113-logcat").apply { isDaemon = true }
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    fun registerChannel(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "read" -> {
                    val maxLines = (call.argument<Int>("maxLines") ?: 800).coerceIn(50, 5000)
                    worker.execute {
                        val reply = try {
                            read(maxLines)
                        } catch (t: Throwable) {
                            mapOf<String, Any>(
                                "ok" to false,
                                "lines" to emptyList<String>(),
                                "error" to "${t.javaClass.simpleName}: ${t.message ?: "unknown"}",
                                "pid" to android.os.Process.myPid(),
                            )
                        }
                        mainHandler.post { result.success(reply) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun read(maxLines: Int): Map<String, Any> {
        val pid = android.os.Process.myPid()
        val commands = mutableListOf<List<String>>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            commands.add(
                listOf(
                    "/system/bin/logcat", "-d", "-v", "threadtime",
                    "-t", maxLines.toString(), "--pid=$pid",
                )
            )
        }
        commands.add(listOf("/system/bin/logcat", "-d", "-v", "threadtime", "-t", maxLines.toString()))
        commands.add(listOf("logcat", "-d", "-v", "threadtime", "-t", maxLines.toString()))

        var lastError = "logcat returned no output"
        for (command in commands) {
            val process = try {
                ProcessBuilder(command).redirectErrorStream(true).start()
            } catch (t: Throwable) {
                lastError = "${t.javaClass.simpleName}: ${t.message ?: "cannot start logcat"}"
                continue
            }

            val killer = Thread {
                try {
                    Thread.sleep(TIMEOUT_MS)
                    try {
                        process.exitValue()
                    } catch (_: IllegalThreadStateException) {
                        process.destroy()
                    }
                } catch (_: InterruptedException) {
                    // Expected when the process finishes first.
                }
            }.apply { isDaemon = true }
            killer.start()

            val output = try {
                process.inputStream.bufferedReader().use { it.readText() }
            } catch (t: Throwable) {
                lastError = "${t.javaClass.simpleName}: ${t.message ?: "cannot read logcat"}"
                ""
            } finally {
                killer.interrupt()
            }
            val exitCode = try {
                process.waitFor()
            } catch (_: InterruptedException) {
                -1
            }

            val lines = output.lineSequence()
                .filter { it.isNotBlank() && !it.startsWith("---------") }
                .toList()
            val pidFiltered = if (command.any { it.startsWith("--pid=") }) {
                lines
            } else {
                val pattern = Regex("""^\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\.\d{3}\s+$pid\s""")
                lines.filter { pattern.containsMatchIn(it) }
            }

            if (pidFiltered.isNotEmpty()) {
                return mapOf<String, Any>(
                    "ok" to true,
                    "lines" to pidFiltered.takeLast(maxLines),
                    "error" to "",
                    "pid" to pid,
                )
            }
            if (exitCode == 0 && lines.isEmpty()) {
                return mapOf<String, Any>("ok" to true, "lines" to emptyList<String>(), "error" to "", "pid" to pid)
            }
            if (lines.isNotEmpty()) {
                lastError = "logcat output did not contain this process (pid=$pid)"
            }
            if (exitCode != 0) {
                lastError = output.take(500).ifBlank { "logcat exited with code $exitCode" }
            }
        }

        return mapOf<String, Any>(
            "ok" to false,
            "lines" to emptyList<String>(),
            "error" to lastError,
            "pid" to pid,
        )
    }
}
