package com.n1g31.z3nf113

import android.annotation.TargetApi
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Environment
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Crash forensics during startup - "black box" without adb environment.
 *
 * ## Why do we need it?
 * When users reported that "the app crashes when opening it", we couldn't get any information: the cloud computer does not have wireless adb and release packages.
 * And without logcat. Previously, we could only rely on the **startup milestone** of `WebdavDebugLog` to infer "at which step the collapse occurred".
 * But it has two blind spots:
 * 1. When crashing before Dart (engine/native/Activity initialization), there will be **not a single line of log**,
 * Can’t explain why;
 * 2. The user has installed the release package, and the log switch is turned off by default - asking him to turn it on first before reproducing is equivalent to asking him to first
 * Install a diagnostic version.
 *
 * This module uses Android official [ApplicationExitInfo] (API 30+) to solve the problem of "why the last process died"
 * The authoritative record is placed on the disk at the earliest time of next startup, with zero user operation. Key points: ** records are retained by the system.
 * It has nothing to do with whether our Dart code can run** - this is the only key to the "crash at startup" scenario.
 *
 * ## Timing
 * [capture] is called in `MainActivity.attachBaseContext()` (earlier than `onCreate`,
 * Create FlutterEngine in `super.onCreate()`, load libflutter.so **before**).
 * Therefore, even if the crash occurs during native library loading/engine initialization, this module has already recorded the last
 * I have finished writing the **this startup attempt** - you will see "Last time it crashed in this section" when you start it next time.
 *
 * ## Placement strategy (dual directories, protecting each other)
 * - Private directory `filesDir/crash_forensics/`: **Does not require any permissions, must be writable**, is an authoritative archive.
 * Reports are not lost when crashes occur repeatedly.
 * - Public directory `/storage/emulated/0/Z3nF113/crash/`: co-located with `webdav_debug.log`,
 * Users can take it out using any file manager. Storage permission is required, so the export is automatically triggered after startup on the Dart side.
 * (see [exportToPublic]), failure does not affect private archives.
 *
 * ## Idempotent
 * The report file name contains the crash timestamp (`exit_<milliseconds>_<reason>.txt`). The same crash every time after
 * It will be listed by the system during startup, and you can rely on "skip the file if it already exists" to naturally remove duplicates.
 *
 * ## "Suppress copy" and "If the user deletes it, do not make it back again" (suppress list)
 * Private archives are the **only truth**, public directories are just mirrors ⇒ Whatever is missing in the public directory, fill it in. But this brings a
 * Counter-intuitive consequences: **After the user clears `Z3nF113/crash/`, the old report will be restored as it is next time it is started**
 * (2026-09-28 User’s actual test feedback “After deleting it, a bunch of them appeared again, thinking it collapsed again”). Clearing app data won’t cure it——
 * Once the private file is gone, [collectViaExitInfo] will be re-imported from the system history.
 *
 * Therefore the export accepts a [suppress] list of report names that have been delivered but are no longer in the public directory,
 * It is regarded as "user-initiated deletion" and will not be re-copied**. The list is maintained by Dart-side persistence (see
 * `CrashForensicsService.checkPreviousExit`), this class **does not introduce any persistent state**——
 * Its failure mode must always be "degenerate and make one copy at a time" rather than "silent loss of evidence".
 *
 * ## Security constraints
 * - All Entries `try/catch (Throwable)`: Forensics must not become a new source of crashes.
 * - API 30+ calls are all isolated within the [TargetApi] method, and the call point has `SDK_INT` judgment,
 * This class is guaranteed to never be loaded on API<30 devices [ApplicationExitInfo].
 * - Only read and write your own directory, do not apply for new permissions, and do not connect to the Internet.
 */
object CrashForensics {

    private const val TAG = "Z3nF113Crash"

    /** Private archive directory name (located under `filesDir`). */
    private const val DIR_NAME = "crash_forensics"

    /**
     * The maximum number of bytes written by trace (ANR trace/native tombstone).
     *
     * ⚠️ Was 48KB - Lessons from issue #50 (TECNO KJ6 ANR): ANR trace's thread press
     * tid sorting, Flutter's `1.ui` (Dart isolate) threads are ranked in the middle and lower sections of the list,
     * 48KB just cuts it off, resulting in "the main thread is idle but KeyEvent has no receipt for 5s" ANR
     * There is no way to see what the UI isolate is doing at the time. 128KB fully covers a typical 56-thread
     * ANR trace (the total size is about 60~80KB), and the dozens of KB of memory read will not affect startup.
     */
    private const val MAX_TRACE_BYTES = 128 * 1024

    /** The maximum number of reports to keep in a private directory (the oldest ones will be deleted). */
    private const val MAX_PRIVATE_FILES = 40

    /** The maximum number of reports to keep in the public directory. */
    private const val MAX_PUBLIC_FILES = 20

    /** The maximum number of system exit records that can be retrieved at a time. */
    private const val MAX_EXIT_RECORDS = 25

    /** Extract the timestamp from the report file name (see [stampOf]). */
    private val DIGITS_REGEX = Regex("\\d+")

    // ── reason constant of ApplicationExitInfo ─────────────────────────────
    //
    // Deliberately written as **literal** instead of `ApplicationExitInfo.REASON_*`: those constants follow API 30
    // Classes appear together, and writing them as literals can make "this file never touch this class on API<30"
    // It can be checked at a glance (constant references will be inlined, but the difference cannot be seen during code review. This project has been implemented in Android
    // The @hide / version difference stumbled upon).
    private const val REASON_EXIT_SELF = 1
    private const val REASON_SIGNALED = 2
    private const val REASON_LOW_MEMORY = 3
    private const val REASON_CRASH = 4
    private const val REASON_CRASH_NATIVE = 5
    private const val REASON_ANR = 6
    private const val REASON_INITIALIZATION_FAILURE = 7

    /**
     * Reason for exit "worthy of reporting".
     *
     * Deliberately **excluding** `REASON_EXIT_SELF` (normal suicide, such as clearing the task stack),
     * `REASON_USER_REQUESTED` (user requests to stop), `REASON_LOW_MEMORY` (system recycling,
     * Every background application has it, it’s all noise). Only four categories that truly represent "abnormal death" are left.
     */
    private val INTERESTING = setOf(
        REASON_CRASH,               // Java/Kotlin Uncaught exception
        REASON_CRASH_NATIVE,        // native crash (libflutter/libmpv/SIGSEGV)
        REASON_ANR,                 // Unresponsive and killed by the system
        REASON_INITIALIZATION_FAILURE, // Process initialization failed (including engine/class loading level)
    )

    // ══════════════════════════════════════════════════════════════════
    // Entrance
    // ══════════════════════════════════════════════════════════════════

    /**
     * Called before `super` of `MainActivity.onCreate()`: Synchronous loading Java uncaught exception
     * To get the bottom of it, put the last abnormal exit recorded by the system into a low-priority background thread.
     *
     * ## Why forensics is no longer synchronized (v3.7.7 cold start timeout fix)
     * [collectViaExitInfo] will call `getHistoricalProcessExitReasons` synchronously to read items one by one
     * ANR trace/tombstone up to 128KB, rewrite files and clean up old reports. A single time is indeed on the millisecond level.
     * But when "opening a large compressed package triggers ANR → the process is killed by the system → restart immediately", the system is still writing ANR
     * Trace and dialog unresponsive dialog boxes, the disk and Binder are very crowded, and this period of synchronized IO will significantly prolong the cold start.
     * The main thread is occupied, and multiple ContentProviders may crash after initialization.
     * `timeout publishing content providers`（INITIALIZATION_FAILURE）。
     *
     * ## Security
     * The crash record is left by the system and will not be lost if it is not retrieved this time; [capture] is idempotent (the report name contains crash
     * timestamp, if it already exists, it will be skipped) and will be added next time it is started or on the Dart side `exportToPublicDir`.
     * The real "crash at startup" is revealed by the synchronously installed [installJavaHandler] and system records.
     * Therefore, moving the order out of the main thread will not lose evidence.
     */
    @JvmStatic
    fun captureOnStartup(context: Context) {
        installJavaHandler(context)
        val appCtx = try {
            context.applicationContext ?: context
        } catch (_: Throwable) {
            context
        }
        try {
            Thread(Runnable {
                try {
                    android.os.Process.setThreadPriority(
                        android.os.Process.THREAD_PRIORITY_BACKGROUND)
                } catch (_: Throwable) {
                }
                capture(appCtx)
            }, "z3nf113-crash-forensics").apply {
                isDaemon = true
                priority = Thread.MIN_PRIORITY
                start()
            }
        } catch (t: Throwable) {
            // When the thread cannot even be started (extremely low memory), it degenerates into synchronous forensics to ensure that evidence is not lost.
            Log.w(TAG, "background capture unavailable: ${t.javaClass.simpleName}")
            capture(appCtx)
        }
    }

    /**
     * Read the abnormal exit recorded by the system and drop it to disk (idempotent, can be called repeatedly).
     *
     * Read only [ActivityManager.getHistoricalProcessExitReasons], do not clear system records ——
     * Deduplication relies on filenames, so repeated calls are safe.
     */
    @JvmStatic
    fun capture(context: Context) {
        try {
            // Positive judgment written as `>= R` (rather than early retirement): Lint's version flow analysis identifies the former
            // The most reliable, ensuring that API 30+ calls will not be judged as reachable on lower version devices.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                collectViaExitInfo(context)
            } else {
                // API < 30 No ApplicationExitInfo. At this point the Java layer crash is still caused by
                // [installJavaHandler] is overwritten, but native crash (SIGSEGV) cannot be obtained.
                writeUnsupportedNote(context)
            }
        } catch (t: Throwable) {
            // Failure in forensics must not affect startup.
            Log.w(TAG, "capture failed: ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    /**
     * Copies private archives to a public directory accessible to users (`/storage/emulated/0/Z3nF113/crash/`).
     *
     * Called by the Dart side after startup (when the status of storage permissions is determined). **Skip if the target already exists**,
     * So the "number of new copies" in the return value naturally means "a new report really appeared this time", and the caller decides accordingly.
     * Whether to prompt the user.
     *
     * [suppress] = **Do not fill in** the report name (Dart-side persistent ledger minus the public directory status ⇒
     * That is, "those that the user has deleted" (see class annotation for details). The files in the list were **not copied** even though they knew they existed in the private directory.
     * And included in the `suppressed` item of the return value, it is convenient to explain "why my report did not come back" later.
     *
     * Return: `ok:<new>:<skipped>:<suppressed>:<directory>` / `no-reports` / `mkdir-failed:<directory>` /
     * `error:<exception name>:<message>`. **Never throw an exception**.
     */
    @JvmStatic
    fun exportToPublic(context: Context, suppress: Set<String>): String {
        return try {
            val src = privateDir(context)
            if (!src.isDirectory) return "no-reports"
            val files = src.listFiles { f -> f.isFile && f.name.endsWith(".txt") }
            if (files.isNullOrEmpty()) return "no-reports"

            val dst = publicDir()
            if (!dst.isDirectory && !dst.mkdirs()) {
                return "mkdir-failed:${dst.absolutePath}"
            }
            var added = 0
            var skipped = 0
            var suppressed = 0
            for (f in files) {
                val target = File(dst, f.name)
                if (target.exists()) {
                    skipped++
                    continue
                }
                // It was once delivered and is now no longer in the public directory ⇒ Deleted by the user voluntarily ⇒ No longer restored.
                // The judgment only looks at the **file name**: the file name contains the crash timestamp, and the same report always has the same name.
                if (f.name in suppress) {
                    suppressed++
                    continue
                }
                try {
                    f.copyTo(target, overwrite = false)
                    added++
                } catch (_: Throwable) {
                    // Failure of a single file does not affect the rest
                }
            }
            trimDir(dst, MAX_PUBLIC_FILES)
            "ok:$added:$skipped:$suppressed:${dst.absolutePath}"
        } catch (t: Throwable) {
            "error:${t.javaClass.simpleName}:${t.message}"
        }
    }

    /** Overview of the archive directory used for diagnostic logs (`private=12:filesDir/...;public=...`). */
    @JvmStatic
    fun describe(context: Context): String {
        return try {
            val p = privateDir(context)
            val n = p.listFiles { f -> f.isFile && f.name.endsWith(".txt") }?.size ?: 0
            "private=$n:${p.absolutePath};public=${publicDir().absolutePath}"
        } catch (t: Throwable) {
            "error:${t.javaClass.simpleName}:${t.message}"
        }
    }

    /**
     * Register Dart ↔ native channel.
     *
     * Putting it in this class instead of `MainActivity` is to make `MainActivity.kt` (CRLF, large,
     * Multiple AI concurrent hotspot files) only add one line of calls.
     *
     * `context` is passed in by the registered party and immediately retrieved `applicationContext` to save - cannot be obtained in the channel callback
     * Activity, nor should it be held. **Deliberately not using reflection `ActivityThread.currentApplication()`**:
     * That is `@hide` API, which is expressly prohibited by this project (it may explode during compilation/runtime, and `flutter analyze`
     * Does not cover Kotlin at all, only exposed when building on real machines).
     */
    @JvmStatic
    fun registerChannel(messenger: BinaryMessenger, context: Context) {
        val appCtx = try {
            context.applicationContext ?: context
        } catch (_: Throwable) {
            context
        }
        MethodChannel(messenger, "com.n1g31.z3nf113/crash_forensics").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            try {
                when (call.method) {
                    // Trigger a forensic (idempotent) + export to a public directory and return the result description.
                    // Parameter = list of report names for "do not fill in" (those that have been deleted by the user), see [exportToPublic].
                    "exportToPublicDir" ->
                        result.success(exportToPublic(appCtx, readSuppressNames(call.arguments)))
                    // The Dart side does not catch the error and writes to the disk (Dart itself will also directly write the public directory, here is the bottom line).
                    "recordDartError" -> {
                        val args = call.arguments as? Map<*, *>
                        val kind = args?.get("kind") as? String ?: "DartError"
                        val message = args?.get("message") as? String ?: ""
                        val stack = args?.get("stack") as? String ?: ""
                        result.success(recordDartError(appCtx, kind, message, stack))
                    }
                    "describe" -> result.success(describe(appCtx))
                    else -> result.notImplemented()
                }
            } catch (t: Throwable) {
                result.error("CRASH_FORENSICS_ERROR", t.message, null)
            }
        }
    }

    /**
     * Get the set of "do not fill in" report names (those that have been deleted by the user) from the channel parameters.
     *
     * Deliberately made to be extremely tolerant: missing parameters, incorrect types, or even other shapes will all **degenerate into an empty set**
     * (= maintain the old full backup behavior). "Multiple copies" on the evidence collection link are acceptable.
     * "Copying less evidence because of abnormal parameters" is unacceptable.
     */
    private fun readSuppressNames(args: Any?): Set<String> {
        return try {
            when (args) {
                null -> emptySet()
                // Dart directly passes `List<String>` (the simplest form)
                is List<*> -> args.filterIsInstance<String>().toSet()
                // Also accepts `{"suppress": [...]}` to facilitate adding other parameters in the future.
                is Map<*, *> ->
                    (args["suppress"] as? List<*>)?.filterIsInstance<String>()?.toSet() ?: emptySet()
                else -> emptySet()
            }
        } catch (_: Throwable) {
            emptySet()
        }
    }

    // ══════════════════════════════════════════════════════════════════
    // Java uncaught exceptions
    // ══════════════════════════════════════════════════════════════════
    private class JavaCrashHandler(
        private val appCtx: Context,
        private val previous: Thread.UncaughtExceptionHandler?,
    ) : Thread.UncaughtExceptionHandler {
        override fun uncaughtException(t: Thread, e: Throwable) {
            try {
                val body = buildString {
                    append(header(appCtx, "Java/Kotlin Uncaught exception"))
                    append("Thread: ${t.name}\n")
                    append("Exception: ${e.javaClass.name}\n")
                    append("Message: ${e.message?:"-"}\n")
                    append("\n--- stacktrace ---\n")
                    // Log.getStackTraceString is Android public API, which will print out the cause chain together.
                    append(Log.getStackTraceString(e))
                }
                writeReport(appCtx, "java_crash_${System.currentTimeMillis()}.txt", body)
            } catch (_: Throwable) {
                // The bottom of the pocket
            }
            // Chain call the original handler: never swallow the default behavior of the system/other libraries (otherwise it will cover up
            // A real crash dialog makes the problem harder to find).
            previous?.uncaughtException(t, e)
        }
    }

    private fun installJavaHandler(context: Context) {
        try {
            val appCtx = context.applicationContext ?: context
            val previous = Thread.getDefaultUncaughtExceptionHandler()
            // Idempotent: Repeated installation will make the handler chain longer and longer
            if (previous is JavaCrashHandler) return
            Thread.setDefaultUncaughtExceptionHandler(JavaCrashHandler(appCtx, previous))
        } catch (t: Throwable) {
            Log.w(TAG, "installJavaHandler failed: ${t.message}")
        }
    }

    // ══════════════════════════════════════════════════════════════════
    //  ApplicationExitInfo（API 30+）
    // ══════════════════════════════════════════════════════════════════

    @TargetApi(Build.VERSION_CODES.R)
    private fun collectViaExitInfo(context: Context) {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return
        val records: List<ApplicationExitInfo> =
            am.getHistoricalProcessExitReasons(context.packageName, 0, MAX_EXIT_RECORDS)
        val dir = privateDir(context)
        for (info in records) {
            if (info.reason !in INTERESTING) continue
            val name = "exit_${info.timestamp}_${info.reason}.txt"
            // Idempotent: The same crash will be listed on every subsequent startup, and will be skipped if evidence has been obtained.
            if (File(dir, name).exists()) continue
            writeReport(context, name, buildExitReport(context, info))
        }
        trimDir(dir, MAX_PRIVATE_FILES)
    }

    @TargetApi(Build.VERSION_CODES.R)
    private fun buildExitReport(context: Context, info: ApplicationExitInfo): String {
        return buildString {
            append(header(context, "The process exited abnormally (${reasonName(info.reason)})"))
            append("Crash time: ${formatTime(info.timestamp)}\n")
            append("Timestamp: ${info.timestamp}\n")
            append("Reason code: ${info.reason} (${reasonName(info.reason)})\n")
            append("status    : ${info.status}\n")
            append("importance: ${info.importance}\n")
            append("pid       : ${info.pid}\n")
            append("description: ${info.description ?: "-"}\n")
            append("\n--- trace (up to ${MAX_TRACE_BYTES / 1024}KB)---\n")
            append(readTrace(info))
        }
    }

    /**
     * Read crash trace.
     *
     * `REASON_CRASH_NATIVE` When this is **tombstone** (including the registers and call stack of the crashed thread),
     * `REASON_ANR` is ANR trace (the stack of all threads) - these two are exactly the judgment of "crash in native"
     * Library or Dart" is the most direct evidence. Truncation to [MAX_TRACE_BYTES] is still necessary: extreme scenarios
     * (Hundreds of threads + huge ANR trace) Full write will slow down startup; upper limit is as per issue #50 Lessons learned from
     * 48KB mentions 128KB to ensure that the Flutter `1.ui` thread segment is not cut off (see constant comments).
     */
    @TargetApi(Build.VERSION_CODES.R)
    private fun readTrace(info: ApplicationExitInfo): String {
        return try {
            val stream = info.traceInputStream ?: return "(The system does not provide trace)"
            stream.use { input ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(8 * 1024)
                var total = 0
                while (total < MAX_TRACE_BYTES) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    val take = minOf(n, MAX_TRACE_BYTES - total)
                    out.write(buf, 0, take)
                    total += take
                }
                val raw = out.toByteArray()
                if (raw.isEmpty()) "(trace is empty)" else readableTrace(raw)
            }
        } catch (t: Throwable) {
            "(Failed to read trace: ${t.javaClass.simpleName}: ${t.message})"
        }
    }

    /**
     * Android 11+'s `REASON_CRASH_NATIVE` trace is **protobuf serialized
     * tombstone**, not text: the old way of writing `String(bytes, UTF_8)` would add the length prefix to
     * The register bytes are decoded into gibberish that fills the screen (this is the report of issue #61, in 59735 characters
     * Only a few dozen lines can really be read).
     *
     * There are two types of processing:
     * - Basically textual (ANR trace) → As-is UTF-8 decoding;
     * - Binary → Extract printable ASCII strings of length ≥ 4 and output them line by line, folding the remaining bytes into
     * `[<binary N bytes>]`. FATAL line, crash thread stack, so path, build-id will all
     * With complete retention, the report changes from "a bunch of gibberish" to a readable log that can be directly located.
     *
     * The criterion only counts control characters (< 0x20), and does not count ≥ 0x80 as binary: ANR Chinese in trace
     * Path/thread names are therefore not misinterpreted.
     */
    private fun readableTrace(raw: ByteArray): String {
        var control = 0
        for (b in raw) {
            val v = b.toInt() and 0xFF
            if (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) control++
        }
        if (control * 20 < raw.size) {
            return String(raw, Charsets.UTF_8).ifBlank { "(trace is empty)" }
        }

        val sb = StringBuilder()
        sb.append("[binary tombstone ${raw.size} bytes; The following is the printable content]\n")
        var i = 0
        var skipped = 0
        while (i < raw.size && sb.length < 64 * 1024) {
            val v = raw[i].toInt() and 0xFF
            if (!isPrintable(v)) {
                i++
                skipped++
                continue
            }
            val start = i
            while (i < raw.size && isPrintable(raw[i].toInt() and 0xFF)) i++
            val run = i - start
            if (run >= 4) {
                if (skipped > 0) {
                    sb.append("[<binary ").append(skipped).append(" bytes>]\n")
                    skipped = 0
                }
                val line = String(raw, start, run, Charsets.UTF_8)
                sb.append(line)
                if (!line.endsWith('\n')) sb.append('\n')
            } else {
                // Printable fragments that are too short are mostly fragments of field names in protobuf and are discarded.
                skipped += run
            }
        }
        if (skipped > 0) {
            sb.append("[<binary ").append(skipped).append(" bytes>]\n")
        }
        return sb.toString().ifBlank { "(trace is empty)" }
    }

    private fun isPrintable(v: Int): Boolean =
        v == 0x09 || v == 0x0A || v == 0x0D || (v in 0x20..0x7E)

    private fun reasonName(code: Int): String = when (code) {
        REASON_EXIT_SELF -> "EXIT_SELF (normal exit)"
        REASON_SIGNALED -> "SIGNALED (killed by signal)"
        REASON_LOW_MEMORY -> "LOW_MEMORY (Insufficient memory is recycled)"
        REASON_CRASH -> "CRASH(Java/Kotlin UncaughtException)"
        REASON_CRASH_NATIVE -> "CRASH_NATIVE (native crash)"
        REASON_ANR -> "ANR (no response)"
        REASON_INITIALIZATION_FAILURE -> "INITIALIZATION_FAILURE (process initialization failed)"
        else -> "OTHER($code)"
    }

    // ══════════════════════════════════════════════════════════════════
    // Dart side error
    // ══════════════════════════════════════════════════════════════════

    /**
     * Logs an uncaught error by the Dart layer.
     *
     * Note: Dart layer errors usually **not** kill the process (Flutter only prints by default), so it probably won't
     * Appears in [ApplicationExitInfo]; but is often the source of "unusual behavior seen by users"
     * And it may happen before native crashes (the log can give the chronological order). So keep it in separate file.
     */
    private fun recordDartError(ctx: Context, kind: String, message: String, stack: String): String {
        return try {
            val body = buildString {
                append(header(ctx, "Dart uncaught error ($kind)"))
                append("Error: $message\n")
                append("\n--- stack ---\n")
                append(stack.ifBlank { "(no stack)" })
            }
            val name = "dart_error_${System.currentTimeMillis()}.txt"
            writeReport(ctx, name, body)
            // ⚠️ Only mirror **this new report** and deliberately do not do a full complement copy: the full complement copy must be brought to the Dart side
            // The suppressed list is maintained, but it cannot be obtained here - if you copy it in full here, the user will be deleted.
            // The old reports have been added together, which is exactly the phenomenon to be repaired this time.
            mirrorToPublic(File(privateDir(ctx), name))
            "ok:$name"
        } catch (t: Throwable) {
            "error:${t.javaClass.simpleName}:${t.message}"
        }
    }

    // ══════════════════════════════════════════════════════════════════
    // general tools
    // ══════════════════════════════════════════════════════════════════

    private fun privateDir(context: Context): File = File(context.filesDir, DIR_NAME)

    private fun publicDir(): File =
        File(Environment.getExternalStorageDirectory(), "Z3nF113/crash")

    /**
     * Mirror a **single** private report to a public directory (without touching the rest of the files).
     *
     * Deliberately separated from the full complement copy of [exportToPublic]: the full complement copy must carry the suppression list provided by Dart.
     * (Old reports deleted by the user will no longer be restored), and the path of "just write a new piece of evidence and make it visible immediately" does not require
     * That list must not be turned into a full copy - otherwise it will bring back the old reports deleted by the user.
     *
     * If the target already exists, the public directory cannot be created, or a single file fails to be copied, false will be returned silently:
     * Private archives are authoritative, and mirroring failures will not affect evidence collection.
     */
    private fun mirrorToPublic(srcFile: File): Boolean {
        return try {
            if (!srcFile.isFile) return false
            val dst = publicDir()
            if (!dst.isDirectory && !dst.mkdirs()) return false
            val target = File(dst, srcFile.name)
            if (target.exists()) return false
            srcFile.copyTo(target, overwrite = false)
            trimDir(dst, MAX_PUBLIC_FILES)
            true
        } catch (_: Throwable) {
            false
        }
    }

    /** The report has a unified header: "Which package, which model, and which Android" should be nailed down first. */
    private fun header(context: Context, title: String): String {
        return buildString {
            append("==================== Z3nF113 Crash Forensics ====================\n")
            append("Type: $title\n")
            append("Generation time: ${formatTime(System.currentTimeMillis())}\n")
            append("Package name: ${context.packageName}\n")
            append("Version: ${versionText(context)}\n")
            append("Installation time: ${installTimeText(context)}\n")
            append("Android   : ${Build.VERSION.RELEASE} (SDK ${Build.VERSION.SDK_INT})\n")
            append("Model: ${Build.MANUFACTURER} ${Build.MODEL}\n")
            append("ABI       : ${Build.SUPPORTED_ABIS.joinToString(",")}\n")
            append("product/hardware: ${Build.PRODUCT} / ${Build.HARDWARE}\n")
            append("==========================================================\n")
        }
    }

    private fun versionText(context: Context): String {
        return try {
            val pi = context.packageManager.getPackageInfo(context.packageName, 0)
            // ⚠️ longVersionCode is the getter of API 28+; minSdk 24, the version must be determined.
            // Otherwise, NoSuchMethodError will occur on devices 24~27 (this project has stipulated: change the native
            // The side must self-check API visibility item by item).
            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                pi.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                pi.versionCode.toLong()
            }
            "${pi.versionName ?: "?"} (code $code)"
        } catch (t: Throwable) {
            "?"
        }
    }

    private fun installTimeText(context: Context): String {
        return try {
            val pi = context.packageManager.getPackageInfo(context.packageName, 0)
            formatTime(pi.lastUpdateTime)
        } catch (t: Throwable) {
            "?"
        }
    }

    /**
     * Write a report to a private directory (fixed filename ⇒ naturally idempotent).
     *
     * Deliberately **not** record a "write a line for every startup" timeline here: that would make noise (every normal
     * Each startup produces a file). "How far has this startup gone?" `[boot]` milestone on Dart side
     * The log is responsible. Comparing the two logs according to the timestamp can restore "which period the last crash occurred."
     */
    private fun writeReport(context: Context, name: String, body: String) {
        try {
            val dir = privateDir(context)
            if (!dir.isDirectory && !dir.mkdirs()) return
            File(dir, name).writeText(body, Charsets.UTF_8)
        } catch (t: Throwable) {
            Log.w(TAG, "writeReport($name) failed: ${t.message}")
        }
    }

    /** API<30 devices write a description (fixed file name, written only once). */
    private fun writeUnsupportedNote(context: Context) {
        try {
            val dir = privateDir(context)
            val f = File(dir, "unsupported_sdk${Build.VERSION.SDK_INT}.txt")
            if (f.exists()) return
            val body = buildString {
                append(header(context, "This machine does not support automatic evidence collection"))
                append("\nNative Android SDK = ${Build.VERSION.SDK_INT}, below 30. \n")
                append("ApplicationExitInfo is only available since API 30 (Android 11),")
                append("Therefore, the \"last abnormal exit reason\" recorded by the system cannot be read. \n")
                append("Java/Kotlin Uncaught exceptions will still be logged (filename starts with java_crash_); \n")
                append("But native crash (including SIGSEGV of libflutter/libmpv) cannot be obtained on this machine. \n")
            }
            if (!dir.isDirectory && !dir.mkdirs()) return
            f.writeText(body, Charsets.UTF_8)
        } catch (_: Throwable) {
        }
    }

    /**
     * When `*.txt` in the directory exceeds [max], delete the oldest one.
     *
     * ⚠️ **Must be sorted by the timestamp in the file name, not `lastModified()`** (revised on 2026-09-28):
     * The files in the public directory are basically a one-time mirror copy, and the mtime is almost the same ⇒ The sorting degenerates into arbitrary order
     * ⇒ When the limit is exceeded, the latest one may be deleted and the old one may be retained, thereby discarding the most valuable piece of evidence.
     * The scenario of "the private archive is saved to [MAX_PRIVATE_FILES] + the public directory is cleared" is exactly this.
     */
    private fun trimDir(dir: File, max: Int) {
        try {
            val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".txt") } ?: return
            if (files.size <= max) return
            files.sortedBy { stampOf(it) }
                .take(files.size - max)
                .forEach { it.delete() }
        } catch (_: Throwable) {
        }
    }

    /**
     * Get the millisecond timestamp from the file name. If it cannot be obtained, it will be reduced to the file modification time.
     *
     * The report name is in the form `exit_<milliseconds>_<reason>.txt` / `java_crash_<milliseconds>.txt` /
     * `dart_error_<milliseconds>.txt`. **Only take the first number**: If you also spell in the following reason code,
     * `exit_<13-digit>_10` becomes a 15-digit number, and will be ranked after the 14-digit number `exit_<13-digit>_5` -
     * So the "older record" was instead judged as "updated", and the sorting was wrong again.
     */
    private fun stampOf(f: File): Long {
        return try {
            DIGITS_REGEX.find(f.name)?.value?.toLongOrNull() ?: f.lastModified()
        } catch (_: Throwable) {
            // Even lastModified() is thrown away (the file has disappeared, etc.): give 0, let it be ranked first and be deleted first.
            0L
        }
    }

    private fun formatTime(millis: Long): String =
        SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US).format(Date(millis))
}
