package com.n1g31.z3nf113

import android.content.pm.PackageManager
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInstaller
import android.content.pm.ResolveInfo
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.StatFs
import android.util.Log
import android.net.Uri
import android.provider.OpenableColumns
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import android.graphics.BitmapFactory
import android.provider.DocumentsContract
import android.graphics.drawable.Icon
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.MotionEvent
import android.view.KeyEvent
import com.ryanheise.audioservice.AudioServiceFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import rikka.shizuku.Shizuku
import java.io.BufferedReader
import java.io.File
import java.io.FileOutputStream
import java.io.InputStreamReader
import java.io.ByteArrayOutputStream
import java.io.BufferedOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import java.util.concurrent.Executors
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ContentResolver
import android.content.IntentFilter
import androidx.core.app.NotificationCompat
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.pdf.PdfRenderer
import android.graphics.Color
import android.os.ParcelFileDescriptor
import android.app.usage.StorageStatsManager
import android.app.AppOpsManager
import android.os.storage.StorageManager
import android.os.Process

import android.media.MediaMetadataRetriever
import androidx.core.content.FileProvider
import java.util.zip.ZipFile
import android.media.audiofx.Equalizer

class MainActivity : AudioServiceFragmentActivity() {
    private val CHANNEL = "com.n1g31.z3nf113/root_shizuku"
    private val STORAGE_CHANNEL = "com.n1g31.z3nf113/storage"
    private var storageEventChannel: MethodChannel? = null
    private val SHIZUKU_REQUEST_CODE = 10001
    private val executor = Executors.newCachedThreadPool()

    /**
     * Thumbnail-decoding thread pool (**fixed at 3 threads**).
     *
     * ## Why it cannot share [executor]
     *
     * [executor] is `newCachedThreadPool()` — **unbounded**. Thumbnail decoding is
     * a **full-resolution** operation (8–33 MB bitmap per decode, see [decodeThumbnailBytes]):
     * dozens of videos requesting thumbnails at once ⇒ dozens of concurrent full-resolution decodes ⇒ hundreds of MB on the native heap ⇒
     * Android calls back `onTrimMemory` ⇒ Dart clears its three caches ⇒ **every thumbnail is re-
     * decoded** ⇒ the cycle repeats. This is one of the positive-feedback loops behind
     * “slow as soon as it opens, slower the more you use it, impossible to diagnose”.
     *
     * Pinning it to 3 threads caps concurrency; excess requests simply queue (each Runnable is tiny),
     * instead of becoming dozens of threads each holding a 1 MB stack.
     */
    private val thumbnailExecutor = Executors.newFixedThreadPool(3)

    /** Target thumbnail edge length (px). Matches the tile size on the Dart-side category page. */
    private val thumbMaxSize = 300
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var safPermissionResult: MethodChannel.Result? = null
    private val SAF_REQUEST_CODE = 10002

    // System file-picker (ACTION_GET_CONTENT / ACTION_PICK) bridge: when another app launches file selection,
    // it converts the file chosen on the Dart side into a document URI and returns it. See SystemFilePickerBridge.kt.
    // ⚠️ It is now a **process-level singleton (object)** and no longer holds state per Activity instance — this Activity
    // uses audio_service's cached engine, so when launched in the background the Activity is destroyed and recreated while Dart
    // does not restart; state must be shared across instances (see the header of SystemFilePickerBridge.kt).

    private val ACTION_CANCEL_OPERATION = "com.n1g31.z3nf113.ACTION_CANCEL_OPERATION"
    private var notificationsChannel: MethodChannel? = null

    // Native PDF page rendering (android.graphics.pdf.PdfRenderer): parsing a large PDF with Syncfusion on the UI
    // isolate synchronously would monopolize the main thread → ANR crash. Instead, native PdfRenderer renders on a background thread (executor)
    // page by page into images; Flutter only displays them, so the main thread stays idle → no more ANRs.
    private val PDF_RENDERER_CHANNEL = "com.n1g31.z3nf113/pdf_renderer"
    private var pdfRendererChannel: MethodChannel? = null

    private fun openPdfDescriptor(path: String): ParcelFileDescriptor {
        return if (path.startsWith("content://")) {
            val uri = Uri.parse(path)
            contentResolver.openFileDescriptor(uri, "r")
                ?: throw Exception("cannot open content uri: $path")
        } else {
            ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
        }
    }

    private val cancelReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == ACTION_CANCEL_OPERATION) {
                notificationsChannel?.invokeMethod("cancelOperationFromNotification", null)
            }
        }
    }

    // Storage-volume hot-plug listener (notifies Dart to refresh when a USB drive/SD card is inserted/removed)
    private val storageReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_MEDIA_MOUNTED,
                Intent.ACTION_MEDIA_UNMOUNTED,
                Intent.ACTION_MEDIA_REMOVED,
                Intent.ACTION_MEDIA_EJECT -> {
                    storageEventChannel?.invokeMethod("onStorageVolumesChanged", null)
                }
            }
        }
    }

    // ===== Icon pinning (shortcut / 1×1 widget) result callback ======
    // requestPinShortcut / requestPinAppWidget are **asynchronous**: the system only emits
    // successCallback after the user taps “Add”. The old implementation passed a null callback and immediately called result.success(true),
    // so the app showed “Added to home screen” even when the user cancelled or the launcher did not support pinning at all.
    // This version waits for the callback with a timeout fallback and returns the real result to Dart:
    //   added / cancelled / unsupported / error
    private val ACTION_ICON_PIN_SHORTCUT = "com.n1g31.z3nf113.ACTION_ICON_PIN_SHORTCUT"
    private val ACTION_ICON_PIN_WIDGET = "com.n1g31.z3nf113.ACTION_ICON_PIN_WIDGET"
    private val ICON_PIN_TIMEOUT_MS = 9000L
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingShortcutResult: MethodChannel.Result? = null
    private var pendingWidgetResult: MethodChannel.Result? = null
    private var shortcutTimeout: Runnable? = null
    private var widgetTimeout: Runnable? = null

    private val iconPinReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_ICON_PIN_SHORTCUT -> finishIconPin(shortcut = true, value = "added")
                ACTION_ICON_PIN_WIDGET -> finishIconPin(shortcut = false, value = "added")
            }
        }
    }

    // ===== Native main-thread watchdog (added 2026-11-28, for diagnostics) ======
    //
    // ## Why it is necessary
    //
    // A “main thread blocked for 1724 ms” measured by the Dart-side probe only shows that the **Android main thread** was
    // occupied for a stretch (the Dart UI isolate runs on the main thread by default; when the main thread stalls, vsync is late and touches and
    // IME key events all queue up ⇒ the user sees “I have to tap twice”), but it **cannot say who occupied it**:
    // Dart code, a third-party plugin (photo_manager / on_audio_query MediaStore queries),
    // or our own native code.
    //
    // This watchdog posts an empty task from a **background thread** to the main-thread Looper every 200 ms and measures its
    // **execution latency**; once it exceeds the threshold, it captures **the main thread's stack at that moment** and writes it to disk.
    // ⇒ The next log directly shows “which stack frame it is stuck in”, pinpointing it in one pass instead of guessing.
    //
    // ## Why it does not become a noise source itself
    //
    // * The probe thread only does “post + await” and never touches main-thread data;
    // * Threshold is 400 ms, and the same block is reported at most once every 2 seconds;
    // * Disk writes happen on the **probe thread** (a background thread), so they never block the main thread in turn;
    // * Only the first 15 stack frames are captured — enough to locate the issue without blowing up the log.
    private fun startMainThreadWatchdog() {
        val mainThread = Looper.getMainLooper().thread
        val watchdog = Thread({
            var lastReportAt = 0L
            var running = true
            while (running && !Thread.currentThread().isInterrupted) {
                val latch = java.util.concurrent.CountDownLatch(1)
                val postedAt = SystemClock.uptimeMillis()
                mainHandler.post { latch.countDown() }
                // ⚠️ **The stack must be captured while the block is still in progress** (fixed 2026-11-28).
                //
                // The previous version “waited for the block to end before capturing”, and only got
                // `MessageQueue.nativePollOnce` (the main thread **idle and waiting**) — a completely
                // information-free stack — a wasted capture. The correct approach: after posting the task, wait only 300 ms;
                // if the task **has not run yet**, the main thread is still occupied ⇒ capture the stack immediately.
                var fired = false
                try {
                    fired = latch.await(300, java.util.concurrent.TimeUnit.MILLISECONDS)
                } catch (e: InterruptedException) {
                    running = false
                }
                if (!running) break
                if (!fired) {
                    val now = SystemClock.uptimeMillis()
                    if (now - lastReportAt > 2000) {
                        lastReportAt = now
                        val delay = now - postedAt
                        appendDiagnosticLog(
                            "[native] main thread blocked ${delay}ms (sampled while blocked)" +
                                " main thread: ${stackOf(mainThread)}" +
                                " | Dart thread: ${dartThreadStack()}"
                        )
                    }
                }
                // Wait for it to actually finish (at most 2 s); otherwise “the post itself” is miscounted as a block.
                try {
                    latch.await(2, java.util.concurrent.TimeUnit.SECONDS)
                } catch (e: InterruptedException) {
                    running = false
                }
                try {
                    Thread.sleep(200)
                } catch (e: InterruptedException) {
                    running = false
                }
            }
        }, "Z3nF113MainThreadWatchdog")
        watchdog.isDaemon = true
        watchdog.start()
    }

    /// Captures the current stack of a thread (first 15 frames).
    private fun stackOf(thread: Thread): String {
        val stack = try {
            thread.stackTrace
        } catch (t: Throwable) {
            emptyArray<StackTraceElement>()
        }
        return stack.take(15).joinToString(" <- ") { f ->
            "${f.className}.${f.methodName}(${f.fileName ?: "?"}:${f.lineNumber})"
        }
    }

    /// Captures the stack of **the thread hosting the Dart isolate**.
    ///
    /// Flutter's Dart UI isolate runs on a dedicated thread named `flutter` (**not**
    /// the Android main thread) ⇒ when Dart is stuck, the Android main thread's stack is “idle and waiting”,
    /// and the real cause is on the Dart thread. When Dart is stuck in synchronous I/O, this stack directly shows
    /// the exact call sites in `java.io.*` / `dart:*`.
    private fun dartThreadStack(): String {
        return try {
            val t = Thread.getAllStackTraces().keys.firstOrNull {
                it.name.contains("flutter", ignoreCase = true) &&
                    it != Thread.currentThread()
            } ?: return "(flutter thread not found)"
            stackOf(t)
        } catch (t: Throwable) {
            "(capture failed: ${t.message})"
        }
    }

    /// Appends one diagnostic line to the same log file used by Dart (the user only needs to grab one file).
    private fun appendDiagnosticLog(line: String) {
        Log.w("Z3nF113Watchdog", line)
        try {
            val dir = File("/storage/emulated/0/Z3nF113")
            if (!dir.exists()) dir.mkdirs()
            val f = File(dir, "webdav_debug.log")
            val ts = java.text.SimpleDateFormat(
                "yyyy-MM-dd'T'HH:mm:ss.SSS",
                java.util.Locale.US
            ).format(java.util.Date())
            f.appendText("[$ts] $line\n")
        } catch (t: Throwable) {
            Log.w("Z3nF113Watchdog", "append failed: ${t.message}")
        }
    }

    // ===== Touch-event forensics (added 2026-11-28) ======
    //
    // ## Why it is necessary
    //
    // User testing (Huawei Enjoy e20) confirmed: for a tap that “does nothing”, **there is not even visual press feedback**,
    // and characters typed on the soft keyboard **never reach the input field**, even though the UI was completely idle at the time.
    // ⇒ The event is lost **before it ever reaches Flutter**.
    //
    // This logging layer cleanly distinguishes two possibilities:
    // * There **is** a record here but **none** on the Flutter side ⇒ the event reached the window but not the engine/framework;
    // * There is **also no** record here ⇒ the event never even reached the app window (consumed by the system layer or another window).
    //
    // ⚠️ **Never write to a file directly inside dispatchTouchEvent** — that runs on the main thread,
    //    and synchronous writes to FUSE external storage **create the very jank we are diagnosing** (this was the pitfall fixed in round seven).
    //    So here we only enqueue strings in memory; a dedicated writer thread flushes them in batches.
    private val touchLogQueue = java.util.concurrent.ConcurrentLinkedQueue<String>()

    private fun startTouchLogger() {
        val writer = Thread({
            while (!Thread.currentThread().isInterrupted) {
                try {
                    val sb = StringBuilder()
                    var n = 0
                    while (n < 200) {
                        val line = touchLogQueue.poll() ?: break
                        sb.append(line)
                        n++
                    }
                    if (sb.isNotEmpty()) {
                        val dir = File("/storage/emulated/0/Z3nF113")
                        if (!dir.exists()) dir.mkdirs()
                        val f = File(dir, "webdav_debug.log")
                        f.appendText(sb.toString())
                    }
                    Thread.sleep(150)
                } catch (e: InterruptedException) {
                    return@Thread
                } catch (t: Throwable) {
                    // Diagnostics must never affect the main flow
                }
            }
        }, "Z3nF113TouchLogger")
        writer.isDaemon = true
        writer.start()
    }

    /// Records every touch event that enters the **app window**.
    ///
    /// Key point: this is the Activity-level `dispatchTouchEvent`, called **before** the view tree.
    /// ⇒ “Is there a record here?” = “Did the touch reach this app's window?”
    /// The soft keyboard occupies its own window, so its key events **do not** appear here (that is expected).
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        val action = ev.actionMasked
        try {
            // Record only down / up / cancel: MOVE events are too dense and would flood the log.
            if (action != MotionEvent.ACTION_MOVE) {
                val name = when (action) {
                    MotionEvent.ACTION_DOWN -> "DOWN"
                    MotionEvent.ACTION_UP -> "UP"
                    MotionEvent.ACTION_CANCEL -> "CANCEL"
                    MotionEvent.ACTION_POINTER_DOWN -> "PTR_DOWN"
                    MotionEvent.ACTION_POINTER_UP -> "PTR_UP"
                    else -> "a$action"
                }
                touchLogQueue.add(
                    "[touch] $name x=${ev.x.toInt()} y=${ev.y.toInt()} " +
                        "eventTime=${ev.eventTime} downTime=${ev.downTime} " +
                        "wall=${System.currentTimeMillis()} " +
                        "pointers=${ev.pointerCount} " +
                        "tool=${ev.getToolType(ev.actionIndex)} " +
                        "source=${ev.source} buttons=${ev.buttonState}\n"
                )
            }
        } catch (t: Throwable) {
            // Diagnostics must never affect the main flow
        }
        val handled = super.dispatchTouchEvent(ev)
        if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_UP ||
            action == MotionEvent.ACTION_CANCEL
        ) {
            touchLogQueue.add(
                "[touch] dispatch result action=$action handled=$handled " +
                    "wall=${System.currentTimeMillis()}\n"
            )
        }
        return handled
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (event.keyCode == KeyEvent.KEYCODE_BACK ||
            event.keyCode == KeyEvent.KEYCODE_ESCAPE
        ) {
            val action = when (event.action) {
                KeyEvent.ACTION_DOWN -> "DOWN"
                KeyEvent.ACTION_UP -> "UP"
                else -> "a${event.action}"
            }
            touchLogQueue.add(
                "[back-key] $action key=${event.keyCode} " +
                    "eventTime=${event.eventTime} downTime=${event.downTime} " +
                    "wall=${System.currentTimeMillis()} repeat=${event.repeatCount}\n"
            )
        }
        return super.dispatchKeyEvent(event)
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        touchLogQueue.add(
            "[back] onBackPressed wall=${System.currentTimeMillis()} " +
                "uptime=${SystemClock.uptimeMillis()}\n" +
                Thread.currentThread().stackTrace.take(12).joinToString("\n") + "\n"
        )
        super.onBackPressed()
    }

    /// Finishes one pin request and returns the result; repeated calls take effect only once.
    private fun finishIconPin(shortcut: Boolean, value: String) {
        if (shortcut) {
            shortcutTimeout?.let { mainHandler.removeCallbacks(it) }
            shortcutTimeout = null
            val pending = pendingShortcutResult
            pendingShortcutResult = null
            pending?.success(value)
        } else {
            widgetTimeout?.let { mainHandler.removeCallbacks(it) }
            widgetTimeout = null
            val pending = pendingWidgetResult
            pendingWidgetResult = null
            pending?.success(value)
        }
    }

    /// PendingIntent used for the pin callback (API 31+ requires explicit mutability).
    private fun iconPinCallback(action: String, requestCode: Int): PendingIntent {
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_IMMUTABLE else 0)
        return PendingIntent.getBroadcast(
            this,
            requestCode,
            Intent(action).setPackage(packageName),
            flags
        )
    }

    private val onRequestPermissionResultListener = Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
        if (requestCode == SHIZUKU_REQUEST_CODE) {
            val granted = grantResult == PackageManager.PERMISSION_GRANTED
            pendingPermissionResult?.success(granted)
            pendingPermissionResult = null
        }
    }

    /**
     * MainActivity is singleTask: when Z3nF113 is already running in the background and another app launches file selection again,
     * it **will not** go through onCreate and only calls back here. We must re-evaluate and actively push to the Dart side,
     * otherwise the user only sees the Z3nF113 home page brought to the foreground and the file picker never appears.
     */
    // ⚠️ The parameter must be declared as a non-null `Intent`: on the Java side it is a platform type, and declaring it as nullable `Intent?`
    // causes an “overrides nothing” compile failure (already hit once on a real-device build).
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        SystemFilePickerBridge.onLaunchIntent(this, intent, notifyDart = true)
        RemoteShortcutBridge.onLaunchIntent(intent, notifyDart = true)
        // Share target (SEND / VIEW): actively pushed to Dart when reused in the background; see ShareIntentBridge.kt.
        ShareIntentBridge.onLaunchIntent(intent, notifyDart = true)
    }

    /**
     * Registers the current Activity instance every time it returns to the foreground.
     * - With the cached engine (audio_service), the Activity is destroyed and recreated, so setResult/finish must target the latest instance;
     * - Whether to enter the file picker is decided by the Dart side, which re-checks getPickerInfo on resume (see
     *   _refreshPickerInfoOnResume in lib/main.dart); this code does not repeat that decision.
     */
    override fun onResume() {
        super.onResume()
        SystemFilePickerBridge.attach(this)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Crash forensics must run **before** super.onCreate(): that step creates the FlutterEngine and
        // loads libflutter.so / libmpv.so, which is exactly where “crash on startup” mostly happens.
        CrashForensics.captureOnStartup(this)
        // System file-picker entry: the intent must be read **before** super.onCreate() — the Dart side
        // queries that state asynchronously after startup (getPickerInfo), later than onCreate returns.
        SystemFilePickerBridge.onLaunchIntent(this, intent)
        // Share-target entry: likewise record the original URI before super (Dart re-checks after permissions are ready).
        ShareIntentBridge.onLaunchIntent(intent, notifyDart = false)
        // Local native crash capture (xCrash, writes to disk only, no reporting): the earlier it is initialized, the more likely crashes during engine loading are captured.
        CrashCaptureBridge.init(this)
        super.onCreate(savedInstanceState)
        // Native main-thread watchdog: corroborates the Dart-side probe (Dart can only see “it is blocked”,
        // while this can directly see “which stack frame it is blocked in”). See [startMainThreadWatchdog].
        startMainThreadWatchdog()
        // Touch-event forensics: enqueue only; a dedicated thread writes to disk (never write files on the main thread).
        startTouchLogger()
        touchLogQueue.add(
            "[input] native input capture started device=${Build.MANUFACTURER}/${Build.MODEL} " +
                "sdk=${Build.VERSION.SDK_INT} wall=${System.currentTimeMillis()}\n"
        )
        try {
            Shizuku.addBinderReceivedListenerSticky {
                // Binder ready
            }
            Shizuku.addRequestPermissionResultListener(onRequestPermissionResultListener)
        } catch (e: Exception) {
            e.printStackTrace()
        }

        try {
            val filter = IntentFilter(ACTION_CANCEL_OPERATION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(cancelReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(cancelReceiver, filter)
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }

        // Register the storage-volume hot-plug listener
        try {
            val storageFilter = IntentFilter().apply {
                addAction(Intent.ACTION_MEDIA_MOUNTED)
                addAction(Intent.ACTION_MEDIA_UNMOUNTED)
                addAction(Intent.ACTION_MEDIA_REMOVED)
                addAction(Intent.ACTION_MEDIA_EJECT)
                addDataScheme("file")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(storageReceiver, storageFilter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(storageReceiver, storageFilter)
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }

        // Register the icon-pinning result receiver (shortcut / widget successCallback is broadcast here)
        try {
            val pinFilter = IntentFilter().apply {
                addAction(ACTION_ICON_PIN_SHORTCUT)
                addAction(ACTION_ICON_PIN_WIDGET)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(iconPinReceiver, pinFilter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(iconPinReceiver, pinFilter)
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }

        // Startup repair: restore the launch alias matching the user's saved icon preference, so “the chosen icon persists after a restart”.
        // Background: older versions set MainActivityDefault to DISABLED when enabling a design_* alternate icon,
        // and component enabled state persists across app updates. Here we reset uniformly to “only the target alias enabled, all others disabled”,
        // which both fixes the missing launcher icon for existing users after an upgrade and ensures a newly chosen alternate icon survives a process restart.
        //
        // Component enabled state persists, so only write aliases whose state mismatches.
        Thread(Runnable {
            try {
                android.os.Process.setThreadPriority(
                    android.os.Process.THREAD_PRIORITY_BACKGROUND)
            } catch (_: Throwable) {
            }
            try {
                val pm = packageManager
                val prefs = getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                val saved = try { prefs.getString("flutter.active_app_icon", "default") } catch (e: Exception) { "default" }
                val aliasMap = mapOf(
                    "classic2" to "com.n1g31.z3nf113.MainActivityClassic2",
                    "classic3" to "com.n1g31.z3nf113.MainActivityClassic3",
                    "classic4" to "com.n1g31.z3nf113.MainActivityClassic4",
                    "cyberpunk" to "com.n1g31.z3nf113.MainActivityCyberpunk",
                    "glassmorphism" to "com.n1g31.z3nf113.MainActivityGlassmorphism",
                    "3d_gradient" to "com.n1g31.z3nf113.MainActivity3DGradient",
                    "glossy_blue" to "com.n1g31.z3nf113.MainActivityGlossyBlue",
                    "paper_gray" to "com.n1g31.z3nf113.MainActivityPaperGray",
                    "metal_frost" to "com.n1g31.z3nf113.MainActivityMetalFrost",
                    "blue_folder" to "com.n1g31.z3nf113.MainActivityBlueFolder",
                    "blue_folder_white" to "com.n1g31.z3nf113.MainActivityBlueFolderWhite",
                    "blue_folder_gradient" to "com.n1g31.z3nf113.MainActivityBlueFolderGradient",
                    "deep_blue_gold" to "com.n1g31.z3nf113.MainActivityDeepBlueGold",
                    "sunset_zf" to "com.n1g31.z3nf113.MainActivitySunsetZf",
                    // Deep Blue Gilded has been promoted to the default icon (application icon + MainActivityDefault),
                    // so it is no longer an alternate alias; the original default icon becomes an alternate (MainActivityOriginal).
                    "original" to "com.n1g31.z3nf113.MainActivityOriginal",
                    "m3_expressive" to "com.n1g31.z3nf113.MainActivityM3Expressive",
                    "minimal_flat" to "com.n1g31.z3nf113.MainActivityMinimalFlat",
                    "neumorphism" to "com.n1g31.z3nf113.MainActivityNeumorphism",
                )
                val target = aliasMap[saved] ?: "com.n1g31.z3nf113.MainActivityDefault"
                // ⚠️ 2026-09-27 incident: when 4 alternate icons were added, this list was not updated; after switching to a new icon, saved
                // could not be found in aliasMap ⇒ target fell back to default ⇒ every start re-ENABLED default,
                // while the new alias was not in the disable list ⇒ the launcher showed two entries, “new icon + default icon”.
                // allAliases reuses legacyIconAliases() directly (the same source of truth as changeAppIcon).
                val allAliases = legacyIconAliases()
                for (alias in allAliases) {
                    val componentName = android.content.ComponentName(this@MainActivity, alias)
                    val desired = if (alias == target) {
                        PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                    } else {
                        PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                    }
                    // Skip when already in the target state: avoids a pointless Binder write on every start.
                    if (pm.getComponentEnabledSetting(componentName) == desired) continue
                    pm.setComponentEnabledSetting(componentName, desired, PackageManager.DONT_KILL_APP)
                }
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }, "z3nf113-icon-restore").apply {
            isDaemon = true
            priority = Thread.MIN_PRIORITY
            start()
        }
    }

    override fun onDestroy() {
        try {
            Shizuku.removeRequestPermissionResultListener(onRequestPermissionResultListener)
        } catch (e: Exception) {
            e.printStackTrace()
        }
        try {
            unregisterReceiver(cancelReceiver)
        } catch (e: Exception) {
            e.printStackTrace()
        }
        try {
            unregisterReceiver(storageReceiver)
        } catch (e: Exception) {
            e.printStackTrace()
        }
        try {
            unregisterReceiver(iconPinReceiver)
            // No callback before the activity is destroyed → treat as cancelled, so the Dart side never hangs forever
            finishIconPin(shortcut = true, value = "cancelled")
            finishIconPin(shortcut = false, value = "cancelled")
        } catch (e: Exception) {
            e.printStackTrace()
        }
        try {
            DesktopLyricService.unregister()
        } catch (e: Exception) {
            e.printStackTrace()
        }
        releaseImageReaderSurfaceProducers()
        super.onDestroy()
    }

    // Flutter does not release these before detaching JNI; queued ImageReader callbacks then crash.
    private fun releaseImageReaderSurfaceProducers() {
        try {
            val engine = flutterEngine ?: return
            val renderer = engine.renderer
            val field = renderer.javaClass.getDeclaredField("imageReaderProducers")
            field.isAccessible = true
            val producers = field.get(renderer) as? List<*> ?: return
            val release = producers.firstOrNull()?.javaClass?.getMethod("release") ?: return
            release.isAccessible = true
            producers.toList().forEach { producer -> release.invoke(producer) }
        } catch (e: ReflectiveOperationException) {
            Log.w("MainActivity", "Unable to release ImageReader surface producers", e)
        } catch (e: SecurityException) {
            Log.w("MainActivity", "Unable to release ImageReader surface producers", e)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == SAF_REQUEST_CODE) {
            val result = safPermissionResult
            safPermissionResult = null
            if (resultCode == RESULT_OK && data != null) {
                val treeUri = data.data
                if (treeUri != null) {
                    try {
                        val takeFlags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                        contentResolver.takePersistableUriPermission(treeUri, takeFlags)
                        
                        var name = "SAF Drive"
                        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
                        contentResolver.query(docUri, null, null, null, null)?.use { cursor ->
                            val nameIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                            if (nameIndex != -1 && cursor.moveToFirst()) {
                                name = cursor.getString(nameIndex)
                            }
                        }

                        result?.success(mapOf(
                            "uri" to treeUri.toString(),
                            "name" to name
                        ))
                    } catch (e: Exception) {
                        result?.error("PERMISSION_ERROR", e.message, null)
                    }
                } else {
                    result?.success(null)
                }
            } else {
                result?.success(null)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Read the current system font path (including theme fonts) so the “Follow system font” option can register it with FontLoader.
        SystemFontBridge.register(flutterEngine.dartExecutor.binaryMessenger, this)
        storageEventChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL)
        SystemFilePickerBridge.registerChannel(flutterEngine.dartExecutor.binaryMessenger)
        ShareIntentBridge.registerChannel(flutterEngine.dartExecutor.binaryMessenger)
        RemoteShortcutBridge.registerChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        RemoteShortcutBridge.onLaunchIntent(intent, notifyDart = false)
        // Safe HEIC/HEIF decoding (issue #61): bypass the engine's AndroidImageGenerator,
        // otherwise a Java decoding exception makes the engine SIGABRT at FML_CHECK.
        HeifDecoderBridge.registerChannel(flutterEngine.dartExecutor.binaryMessenger)
        // In-app logcat reader for the debug log screen.
        DebugLogcatBridge.registerChannel(flutterEngine.dartExecutor.binaryMessenger)
        pdfRendererChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PDF_RENDERER_CHANNEL)
        pdfRendererChannel?.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "pageCount" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) { result.success(0); return@setMethodCallHandler }
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) { result.success(0); return@setMethodCallHandler }
                    executor.execute {
                        var renderer: PdfRenderer? = null
                        try {
                            val pfd = openPdfDescriptor(path)
                            renderer = PdfRenderer(pfd)
                            val count = renderer.pageCount
                            runOnUiThread { result.success(count) }
                        } catch (e: Exception) {
                            runOnUiThread { result.success(0) }
                        } finally {
                            try { renderer?.close() } catch (_: Exception) {}
                        }
                    }
                }
                "renderPage" -> {
                    val path = call.argument<String>("path")
                    val index = call.argument<Int>("index") ?: 0
                    val widthPx = call.argument<Int>("width") ?: 1080
                    if (path.isNullOrEmpty()) { result.error("bad_args", "path empty", null); return@setMethodCallHandler }
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) { result.error("unsupported", "PdfRenderer requires API 21+", null); return@setMethodCallHandler }
                    executor.execute {
                        var renderer: PdfRenderer? = null
                        try {
                            val pfd = openPdfDescriptor(path)
                            renderer = PdfRenderer(pfd)
                            val pageCount = renderer.pageCount
                            if (index < 0 || index >= pageCount) {
                                runOnUiThread { result.error("bad_index", "index $index out of range [0,$pageCount)", null) }
                                return@execute
                            }
                            val page = renderer.openPage(index)
                            try {
                                val maxW = 2000
                                val maxH = 4000
                                var bw = if (widthPx > 0) widthPx else 1080
                                if (bw > maxW) bw = maxW
                                var scale = bw.toFloat() / page.width.toFloat()
                                var h = (page.height * scale).toInt()
                                if (h > maxH) {
                                    h = maxH
                                    scale = h.toFloat() / page.height.toFloat()
                                    bw = (page.width * scale).toInt()
                                }
                                if (bw < 1) bw = 1
                                if (h < 1) h = 1
                                val bitmap = Bitmap.createBitmap(bw, h, Bitmap.Config.ARGB_8888)
                                bitmap.eraseColor(Color.WHITE)
                                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                val outDir = File(cacheDir, "z3nf113_pdf")
                                if (!outDir.exists()) outDir.mkdirs()
                                val safeName = (path.hashCode().toString()) + "_" + index + ".png"
                                val outFile = File(outDir, safeName)
                                FileOutputStream(outFile).use { fos -> bitmap.compress(Bitmap.CompressFormat.PNG, 100, fos) }
                                bitmap.recycle()
                                runOnUiThread { result.success(outFile.absolutePath) }
                            } finally {
                                page.close()
                            }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("render_failed", e.message ?: e.toString(), null) }
                        } finally {
                            try { renderer?.close() } catch (_: Exception) {}
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        NativeTransferHelper.register(this, flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "checkStatus" -> {
                    executor.execute {
                        val isRootAvailable = checkRootAvailable()
                        var isShizukuAvailable = false
                        var shizukuPermissionGranted = false

                        try {
                            if (!Shizuku.pingBinder()) {
                                try {
                                    rikka.shizuku.ShizukuProvider.requestBinderForNonProviderProcess(this)
                                } catch (e: Throwable) {}
                            }
                            isShizukuAvailable = Shizuku.pingBinder()
                            if (isShizukuAvailable) {
                                shizukuPermissionGranted = Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
                            }
                        } catch (e: Throwable) {
                            // Shizuku not installed or unavailable
                        }

                        val res = mapOf(
                            "isRootAvailable" to isRootAvailable,
                            "isShizukuAvailable" to isShizukuAvailable,
                            "shizukuPermissionGranted" to shizukuPermissionGranted
                        )
                        runOnUiThread { result.success(res) }
                    }
                }
                "getStorageSpace" -> {
                    val pathArg = call.argument<String>("path")
                    executor.execute {
                        try {
                            val path = pathArg ?: Environment.getExternalStorageDirectory().path
                            val stat = StatFs(path)
                            val blockSize = stat.blockSizeLong
                            val totalBlocks = stat.blockCountLong
                            val availableBlocks = stat.availableBlocksLong

                            val totalBytes = totalBlocks * blockSize
                            val availableBytes = availableBlocks * blockSize
                            val usedBytes = totalBytes - availableBytes

                            val res = mapOf(
                                "totalBytes" to totalBytes,
                                "availableBytes" to availableBytes,
                                "usedBytes" to usedBytes
                            )
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("STORAGE_ERROR", e.message, null) }
                        }
                    }
                }
                "requestShizukuPermission" -> {
                    try {
                        if (!Shizuku.pingBinder()) {
                            try {
                                rikka.shizuku.ShizukuProvider.requestBinderForNonProviderProcess(this)
                            } catch (e: Throwable) {}
                        }
                        if (Shizuku.pingBinder()) {
                            if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                                result.success(true)
                            } else {
                                pendingPermissionResult = result
                                Shizuku.requestPermission(SHIZUKU_REQUEST_CODE)
                            }
                        } else {
                            pendingPermissionResult = result
                            Shizuku.requestPermission(SHIZUKU_REQUEST_CODE)
                        }
                    } catch (e: Throwable) {
                        e.printStackTrace()
                        result.success(false)
                    }
                }
                "runCommand" -> {
                    val command = call.argument<String>("command") ?: ""
                    val useRoot = call.argument<Boolean>("useRoot") ?: false
                    val fallbackSu = call.argument<Boolean>("fallbackSu") ?: false

                    executor.execute {
                        try {
                            val output = runShellCommand(command, useRoot, fallbackSu)
                            runOnUiThread { result.success(output) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("EXEC_ERROR", e.message, null) }
                        }
                    }
                }
                // Access StorageManager internal APIs via reflection to get storage-volume information
                // to bypass FUSE restrictions on Android/data imposed by some ROMs
                "getStorageVolumes" -> {
                    executor.execute {
                        try {
                            val sm = applicationContext.getSystemService(Context.STORAGE_SERVICE)
                            val methods = arrayListOf<Map<String, Any>>()

                            // Android 10+ (API 29+)
                            try {
                                val getVolumesMethod = sm::class.java.getMethod("getStorageVolumes")
                                val volumes = getVolumesMethod.invoke(sm) as List<*>
                                for (vol in volumes) {
                                    val volAny = vol as Any
                                    val volMap = mutableMapOf<String, Any>()
                                    // Get the volume identifier
                                    try {
                                        val getTypeMethod = volAny::class.java.getMethod("getType")
                                        volMap["type"] = getTypeMethod.invoke(volAny)
                                    } catch (e: Exception) {}
                                    try {
                                        val isEmulatedMethod = volAny::class.java.getMethod("isEmulated")
                                        volMap["isEmulated"] = isEmulatedMethod.invoke(volAny)
                                    } catch (e: Exception) {}
                                    try {
                                        val isMountedMethod = volAny::class.java.getMethod("isMounted")
                                        volMap["isMounted"] = isMountedMethod.invoke(volAny)
                                    } catch (e: Exception) {}
                                    try {
                                        val descriptionMethod = volAny::class.java.getMethod("getDescription")
                                        volMap["description"] = descriptionMethod.invoke(volAny)
                                    } catch (e: Exception) {}
                                    // Get the volume path
                                    try {
                                        val getDirectoryMethod = volAny::class.java.getMethod("getDirectory")
                                        val dir = getDirectoryMethod.invoke(volAny) as File?
                                        if (dir != null) {
                                            volMap["path"] = dir.path
                                        }
                                    } catch (e: Exception) {}
                                    try {
                                        val getIdMethod = volAny::class.java.getMethod("getId")
                                        volMap["id"] = getIdMethod.invoke(volAny)
                                    } catch (e: Exception) {}
                                    methods.add(volMap)
                                }
                            } catch (e: Exception) {
                                // getStorageVolumes not available, try legacy methods
                            }

                            // Android 8-9 (API 26-28)
                            if (methods.isEmpty()) {
                                try {
                                    val getVolumeListMethod = sm::class.java.getMethod("getVolumeList")
                                    val volumes = getVolumeListMethod.invoke(sm) as List<*>
                                    for (vol in volumes) {
                                        val volAny = vol as Any
                                        val volMap = mutableMapOf<String, Any>()
                                        try {
                                            val getStateMethod = volAny::class.java.getMethod("getState")
                                            volMap["state"] = getStateMethod.invoke(volAny)
                                        } catch (e: Exception) {}
                                        try {
                                            val getFullPathMethod = volAny::class.java.getMethod("getFullPath")
                                            volMap["path"] = getFullPathMethod.invoke(volAny)
                                        } catch (e: Exception) {}
                                        methods.add(volMap)
                                    }
                                } catch (e: Exception) {}
                            }

                            // Android 7- (API < 26)
                            if (methods.isEmpty()) {
                                try {
                                    val getExternalStorageDirectoryMethod = Environment::class.java.getMethod("getExternalStorageDirectory")
                                    val dir = getExternalStorageDirectoryMethod.invoke(null) as File
                                    methods.add(mapOf("path" to dir.path, "isEmulated" to true))
                                } catch (e: Exception) {}
                            }

                            runOnUiThread { result.success(methods) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("STORAGE_ERROR", e.message, null) }
                        }
                    }
                }
                // Access the raw path directly with the Java File API (bypasses the shell and runs inside the app process)
                "listRawPath" -> {
                    val rawPathArg = call.argument<String>("path") ?: ""
                    executor.execute {
                        try {
                            val file = File(rawPathArg)
                            val entries = file.list() ?: arrayOf<String>()
                            val listResult = mutableListOf<Map<String, Any>>()
                            for (name in entries) {
                                val child = File(file, name)
                                listResult.add(mapOf(
                                    "name" to name,
                                    "isDirectory" to child.isDirectory,
                                    "length" to child.length(),
                                    "lastModified" to child.lastModified()
                                ))
                            }
                            runOnUiThread { result.success(listResult) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("RAW_PATH_ERROR", e.message, null) }
                        }
                    }
                }
                                "getFileCreationTime" -> {
                    val pathArg = call.argument<String>("path") ?: ""
                    executor.execute {
                        try {
                            var createdMillis = 0L
                            if (pathArg.isNotEmpty()) {
                                val uri = MediaStore.Files.getContentUri("external")
                                val projection = arrayOf(MediaStore.MediaColumns.DATE_ADDED)
                                val selection = "${MediaStore.MediaColumns.DATA} = ?"
                                val selectionArgs = arrayOf(pathArg)
                                applicationContext.contentResolver
                                    .query(uri, projection, selection, selectionArgs, null)
                                    ?.use { cursor ->
                                        if (cursor.moveToFirst()) {
                                            val idx = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_ADDED)
                                            if (idx >= 0) {
                                                val secs = cursor.getLong(idx)
                                                if (secs > 0L) createdMillis = secs * 1000L
                                            }
                                        }
                                    }
                            }
                            runOnUiThread { result.success(createdMillis) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.success(0L) }
                        }
                    }
                }

                "resolveContentUri" -> {
                    val uriString = call.argument<String>("uri") ?: ""
                    executor.execute {
                        try {
                            val uri = Uri.parse(uriString)
                            val contentResolver = applicationContext.contentResolver

                            var fileName = "temp_file"
                            var mimeType = contentResolver.getType(uri) ?: ""

                            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                                if (nameIndex != -1 && cursor.moveToFirst()) {
                                    fileName = cursor.getString(nameIndex)
                                }
                            }

                            if (mimeType.isEmpty()) {
                                val ext = MimeTypeMap.getFileExtensionFromUrl(uriString)
                                if (ext != null) {
                                    mimeType = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: ""
                                }
                            }

                            // Resolve the original real path first, avoiding a copy into the app's private cache (which wastes space and breaks “open containing location”).
                            // Two resolution paths:
                            // ① DocumentsContract: external-storage document URIs (shared by other file managers as
                            //    content://com.android.externalstorage.documents/...) can be
                            //    mapped precisely from the document id to a /storage/emulated/0/... path,
                            //    whereas the MediaStore DATA column often returns null for this provider;
                            // ② MediaStore DATA column: the classic path for media-library URIs.
                            // If the resolved result is readable ⇒ use it directly; if unreadable but the path is explicit (typically Android/data,
                            // where even MANAGE_EXTERNAL_STORAGE cannot get past FUSE) ⇒ mark it restricted,
                            // and let Dart decide: “locate” uses the restricted-directory channel, while “open” copies on demand;
                            // if it cannot be resolved (private providers such as WhatsApp) ⇒ copy into cache.
                            var realPath: String? = null
                            try {
                                realPath = resolveExternalStorageDocument(uri)
                                if (realPath == null) {
                                    val proj = arrayOf(MediaStore.MediaColumns.DATA)
                                    contentResolver.query(uri, proj, null, null, null)?.use { cursor ->
                                        if (cursor.moveToFirst()) {
                                            val dataIndex = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                                            if (dataIndex != -1) {
                                                val p = cursor.getString(dataIndex)
                                                if (!p.isNullOrEmpty() && File(p).exists()) {
                                                    realPath = p
                                                }
                                            }
                                        }
                                    }
                                }
                            } catch (e: Exception) {
                                realPath = null
                            }

                            if (realPath != null) {
                                val readable = File(realPath!!).canRead()
                                val res = mapOf(
                                    "success" to true,
                                    "path" to realPath!!,
                                    "isCache" to false,
                                    "restricted" to !readable,
                                    "fileName" to fileName,
                                    "mimeType" to mimeType
                                )
                                runOnUiThread { result.success(res) }
                            } else {
                                val tempFile = copyContentUriToCache(uri, fileName)
                                    ?: run {
                                        runOnUiThread {
                                            result.error("RESOLVE_ERROR", "Unable to open input stream", null)
                                        }
                                        return@execute
                                    }
                                val res = mapOf(
                                    "success" to true,
                                    "path" to tempFile.absolutePath,
                                    "isCache" to true,
                                    "restricted" to false,
                                    "fileName" to fileName,
                                    "mimeType" to mimeType
                                )
                                runOnUiThread { result.success(res) }
                            }
                        } catch (se: SecurityException) {
                            // The sharer did not grant read permission: no point trying to copy; tell the user directly
                            runOnUiThread { result.error("NO_PERMISSION", se.message, null) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("RESOLVE_ERROR", e.message, null) }
                        }
                    }
                }

                // On-demand copy when the user chooses “open” under a restricted directory (Android/data, etc.):
                // resolveContentUri does not write restricted paths to disk; copying happens only when the content is actually opened.
                "copyContentUriToCache" -> {
                    val uriString = call.argument<String>("uri") ?: ""
                    executor.execute {
                        try {
                            val uri = Uri.parse(uriString)
                            val contentResolver = applicationContext.contentResolver
                            var fileName = "temp_file"
                            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                                if (nameIndex != -1 && cursor.moveToFirst()) {
                                    fileName = cursor.getString(nameIndex)
                                }
                            }
                            val tempFile = copyContentUriToCache(uri, fileName)
                                ?: run {
                                    runOnUiThread {
                                        result.error("RESOLVE_ERROR", "Unable to open input stream", null)
                                    }
                                    return@execute
                                }
                            val res = mapOf(
                                "success" to true,
                                "path" to tempFile.absolutePath
                            )
                            runOnUiThread { result.success(res) }
                        } catch (se: SecurityException) {
                            runOnUiThread { result.error("NO_PERMISSION", se.message, null) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("RESOLVE_ERROR", e.message, null) }
                        }
                    }
                }
                "writeContentUri" -> {
                    val uriString = call.argument<String>("uri") ?: ""
                    val content = call.argument<String>("content") ?: ""
                    executor.execute {
                        try {
                            val uri = Uri.parse(uriString)
                            val contentResolver = applicationContext.contentResolver
                            
                            contentResolver.openOutputStream(uri, "w")?.use { outputStream ->
                                outputStream.write(content.toByteArray(Charsets.UTF_8))
                            }

                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("WRITE_ERROR", e.message, null) }
                        }
                    }
                }
                "getInstalledApps" -> {
                    val includeSystem = call.argument<Boolean>("includeSystem") ?: false
                    executor.execute {
                        try {
                            val apps = getInstalledApps(includeSystem)
                            runOnUiThread { result.success(apps) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("APP_LIST_ERROR", e.message, null) }
                        }
                    }
                }
                "getAppIcon" -> {
                    val packageName = call.argument<String>("packageName") ?: ""
                    executor.execute {
                        try {
                            val bytes = getAppIcon(packageName)
                            runOnUiThread { result.success(bytes) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("ICON_ERROR", e.message, null) }
                        }
                    }
                }
                "getApkIcon" -> {
                    val apkPath = call.argument<String>("apkPath") ?: ""
                    executor.execute {
                        try {
                            val bytes = getApkIcon(apkPath)
                            runOnUiThread { result.success(bytes) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("ICON_ERROR", e.message, null) }
                        }
                    }
                }
                "launchApp" -> {
                    val packageName = call.argument<String>("packageName") ?: ""
                    executor.execute {
                        try {
                            val pm = packageManager
                            val intent = pm.getLaunchIntentForPackage(packageName)
                            if (intent != null) {
                                startActivity(intent)
                                runOnUiThread { result.success(true) }
                            } else {
                                runOnUiThread { result.error("LAUNCH_ERROR", "Launch intent not found", null) }
                            }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("LAUNCH_ERROR", e.message, null) }
                        }
                    }
                }
                "openAppDetails" -> {
                    val packageName = call.argument<String>("packageName") ?: ""
                    executor.execute {
                        try {
                            val intent = Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = Uri.parse("package:$packageName")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("DETAILS_ERROR", e.message, null) }
                        }
                    }
                }
                "uninstallApp" -> {
                    val packageName = call.argument<String>("packageName") ?: ""
                    executor.execute {
                        try {
                            val intent = Intent(Intent.ACTION_DELETE).apply {
                                data = Uri.parse("package:$packageName")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("UNINSTALL_ERROR", e.message, null) }
                        }
                    }
                }
                "installSplitApks" -> {
                    val apkPaths = call.argument<List<String>>("apkPaths") ?: emptyList()
                    installSplitApks(apkPaths, result)
                }
                "installApk" -> {
                    val apkPath = call.argument<String>("apkPath") ?: ""
                    try {
                        val file = java.io.File(apkPath)
                        if (!file.exists()) {
                            result.error("FILE_NOT_FOUND", "APK file not found: $apkPath", null)
                            return@setMethodCallHandler
                        }
                        val uri = androidx.core.content.FileProvider.getUriForFile(
                            this,
                            "${packageName}.fileprovider",
                            file
                        )
                        val intent = android.content.Intent(android.content.Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        // Prefer the system package installer to avoid the “Open with” chooser on devices with multiple installers
                        val resolveInfos = packageManager.queryIntentActivities(intent, 0)
                        val systemInstaller = resolveInfos.firstOrNull {
                            it.activityInfo.packageName in setOf(
                                "com.android.packageinstaller",
                                "com.google.android.packageinstaller"
                            )
                        }
                        if (systemInstaller != null) {
                            intent.setPackage(systemInstaller.activityInfo.packageName)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("INSTALL_ERROR", e.message, null)
                    }
                }
                "checkUsageStatsPermission" -> {
                    val granted = isUsageStatsPermissionGranted()
                    result.success(granted)
                }
                "requestUsageStatsPermission" -> {
                    try {
                        val intent = Intent(android.provider.Settings.ACTION_USAGE_ACCESS_SETTINGS).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("PERMISSION_ERROR", e.message, null)
                    }
                }
                "changeAppIcon" -> {
                    val iconAlias = call.argument<String>("alias") ?: "com.n1g31.z3nf113.MainActivityDefault"
                    executor.execute {
                        try {
                            // Candidate aliases = hardcoded fallback list ∪ activity-alias entries enumerated dynamically for this package.
                            // ⚠️ Past incident (2026-09-27): when 4 alternate icons were added, only the Dart mapping and
                            //    AndroidManifest were updated, and this list was missed ⇒ when switching to a new icon, no entry in the loop
                            //    matched the target, so **every alias was DISABLED** (including MainActivityDefault)
                            //    ⇒ the app had no launcher entry at all; tapping the icon only opened “App info”, and reinstalling was the only fix.
                            //    Dynamic enumeration makes AndroidManifest the single source of truth, so future icons need no change here.
                            val candidates = LinkedHashSet<String>(legacyIconAliases())
                            candidates.addAll(declaredLauncherAliases())

                            // Target alias is not declared ⇒ fail immediately, **never run disable**:
                            // better for this switch to do nothing than to turn off every launch entry.
                            if (!candidates.contains(iconAlias)) {
                                runOnUiThread {
                                    result.error(
                                        "ICON_ERROR",
                                        "alias not declared: $iconAlias",
                                        null
                                    )
                                }
                                return@execute
                            }

                            // Order: enable the target first, then disable the rest. This way, even if an exception occurs or the process is killed midway,
                            // the app always retains a usable launcher entry.
                            packageManager.setComponentEnabledSetting(
                                ComponentName(packageName, iconAlias),
                                PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                                PackageManager.DONT_KILL_APP
                            )
                            for (alias in candidates) {
                                if (alias == iconAlias) continue
                                try {
                                    packageManager.setComponentEnabledSetting(
                                        ComponentName(packageName, alias),
                                        PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                                        PackageManager.DONT_KILL_APP
                                    )
                                } catch (e: Exception) {
                                    // A single component failure does not affect the others, and certainly not the entry that is already enabled.
                                    e.printStackTrace()
                                }
                            }

                            // —— Read-back verification (guards against asynchronous lag/races in some ROMs' PackageManager) ——
                            // The target must be ENABLED, and every other candidate (including MainActivityDefault) must be
                            // DISABLED. A mismatch means this round's settings were not all persisted; retry once automatically;
                            // if it still mismatches after the retry ⇒ report an error and roll back (Dart restores the old icon), avoiding a launcher state with
                            // “new icon + old icon” side by side.
                            fun iconEnabled(a: String): Boolean =
                                packageManager.getComponentEnabledSetting(
                                    ComponentName(packageName, a)
                                ) == PackageManager.COMPONENT_ENABLED_STATE_ENABLED

                            fun othersDisabled(): Boolean {
                                for (alias in candidates) {
                                    if (alias == iconAlias) continue
                                    if (packageManager.getComponentEnabledSetting(
                                            ComponentName(packageName, alias)
                                        ) != PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                                    ) {
                                        return false
                                    }
                                }
                                return true
                            }

                            var verified = iconEnabled(iconAlias) && othersDisabled()
                            if (!verified) {
                                // Retry once: target ENABLED, all others DISABLED (same order as the first attempt).
                                packageManager.setComponentEnabledSetting(
                                    ComponentName(packageName, iconAlias),
                                    PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                                    PackageManager.DONT_KILL_APP
                                )
                                for (alias in candidates) {
                                    if (alias == iconAlias) continue
                                    try {
                                        packageManager.setComponentEnabledSetting(
                                            ComponentName(packageName, alias),
                                            PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                                            PackageManager.DONT_KILL_APP
                                        )
                                    } catch (e: Exception) {
                                        e.printStackTrace()
                                    }
                                }
                                verified = iconEnabled(iconAlias) && othersDisabled()
                            }
                            if (!verified) {
                                runOnUiThread {
                                    result.error(
                                        "ICON_ERROR",
                                        "icon state verification failed after retry",
                                        null
                                    )
                                }
                                return@execute
                            }

                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("ICON_ERROR", e.message, null) }
                        }
                    }
                }
                "isVpnActive" -> {
                    try {
                        val cm = getSystemService(android.content.Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
                        var active = false
                        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.M) {
                            val networks = cm.allNetworks
                            for (net in networks) {
                                val caps = cm.getNetworkCapabilities(net)
                                if (caps != null && caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)) {
                                    active = true
                                    break
                                }
                            }
                        }
                        result.success(active)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "generateMediaThumbnail" -> {
                    val filePath = call.argument<String>("filePath") ?: ""
                    val isVideo = call.argument<Boolean>("isVideo") ?: false
                    // ⚠️ Use a **dedicated** fixed thread pool, not the shared newCachedThreadPool:
                    //
                    // Thumbnail decoding is a full-resolution operation (see [decodeThumbnailBytes]); a single decode can produce
                    // an 8–33 MB bitmap. The shared pool is an unbounded newCachedThreadPool, so dozens of videos
                    // requesting thumbnails at once means dozens of concurrent full-resolution decodes ⇒ hundreds of MB on the native heap ⇒
                    // Android calls back onTrimMemory ⇒ Dart clears its three caches ⇒ every thumbnail
                    // is **re-decoded** ⇒ the cycle repeats (a positive-feedback loop and one of the reasons “the cause is never found”
                    // in the first place).
                    //
                    // Pinning it to 3 threads caps concurrency; queued tasks are just Runnables and do not occupy thread stacks.
                    thumbnailExecutor.execute {
                        try {
                            val bytes = decodeThumbnailBytes(filePath, isVideo)
                            runOnUiThread { result.success(bytes) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.success(null) }
                        }
                    }
                }
                "addHomeScreenShortcut" -> {
                    // Pin the user's “imported image” to the home screen as a shortcut icon.
                    // Returns a string (added / cancelled / unsupported / error) so Dart can distinguish
                    // “user cancelled” from “launcher unsupported”, instead of unconditionally reporting success like the old implementation.
                    val pathArg = call.argument<String>("path")
                    executor.execute {
                        val iconFile = if (!pathArg.isNullOrEmpty()) {
                            File(pathArg)
                        } else {
                            File(applicationContext.filesDir, "custom_icons/custom_app_icon.png")
                        }
                        // Note: do not use result.error; exceptions also return a string, so Dart only handles one type
                        if (!iconFile.exists()) {
                            runOnUiThread { result.success("error") }
                            return@execute
                        }
                        val bitmap = IconImageLoader.loadSquare(iconFile, 432)
                        if (bitmap == null) {
                            runOnUiThread { result.success("error") }
                            return@execute
                        }

                        runOnUiThread {
                            try {
                                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                                    // ShortcutManager does not exist below Android 8.0; the old
                                    // INSTALL_SHORTCUT broadcast receiver has been removed by launchers on 8.0+,
                                    // so report unsupported truthfully instead of faking success.
                                    result.success("unsupported")
                                    return@runOnUiThread
                                }
                                val shortcutManager = getSystemService(Context.SHORTCUT_SERVICE) as? ShortcutManager
                                if (shortcutManager == null || !shortcutManager.isRequestPinShortcutSupported) {
                                    result.success("unsupported")
                                    return@runOnUiThread
                                }
                                if (pendingShortcutResult != null) {
                                    // The previous request has not finished yet; end it first so the Dart side never hangs forever
                                    finishIconPin(shortcut = true, value = "cancelled")
                                }

                                // After changing the image, refresh any 1×1 widgets that were already added
                                Z3nF113IconWidgetProvider.refreshAll(this@MainActivity)

                                val launchIntent = Intent(this@MainActivity, MainActivity::class.java).apply {
                                    action = Intent.ACTION_MAIN
                                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
                                }
                                // On API 26+, use an adaptive bitmap so launchers do not treat a plain bitmap as a “legacy icon”
                                // and add a white background layer with padding; on failure, fall back to a plain bitmap.
                                val icon = try {
                                    Icon.createWithAdaptiveBitmap(bitmap)
                                } catch (e: Exception) {
                                    Icon.createWithBitmap(bitmap)
                                }
                                val shortcutInfo = ShortcutInfo.Builder(this@MainActivity, "z3nf113_custom_shortcut")
                                    .setShortLabel("Z3nF113")
                                    .setLongLabel("Z3nF113")
                                    .setIcon(icon)
                                    .setIntent(launchIntent)
                                    .build()

                                pendingShortcutResult = result
                                // successCallback: broadcast is received only when the user actually taps “Add”
                                shortcutManager.requestPinShortcut(
                                    shortcutInfo,
                                    iconPinCallback(ACTION_ICON_PIN_SHORTCUT, 1001).intentSender
                                )

                                // Timeout fallback: report cancelled truthfully when the user cancels or the launcher does not respond
                                val timeout = Runnable { finishIconPin(shortcut = true, value = "cancelled") }
                                shortcutTimeout = timeout
                                mainHandler.postDelayed(timeout, ICON_PIN_TIMEOUT_MS)
                            } catch (e: Exception) {
                                if (pendingShortcutResult != null) {
                                    finishIconPin(shortcut = true, value = "error")
                                } else {
                                    result.success("error")
                                }
                            }
                        }
                    }
                }
                "requestPinIconWidget" -> {
                    // Pin the “imported image” to the home screen as a 1×1 launch widget.
                    // The widget is drawn by the launcher itself, so it is not bound by “the main icon must be a compile-time resource”,
                    // and AppWidget is available on all launchers (Shortcuts are disabled on some ROMs).
                    runOnUiThread {
                        try {
                            val widgetManager = AppWidgetManager.getInstance(this@MainActivity)
                            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                                !widgetManager.isRequestPinAppWidgetSupported
                            ) {
                                result.success("unsupported")
                                return@runOnUiThread
                            }
                            if (pendingWidgetResult != null) {
                                finishIconPin(shortcut = false, value = "cancelled")
                            }

                            // First refresh existing widgets with the latest image, then request pinning a new one
                            Z3nF113IconWidgetProvider.refreshAll(this@MainActivity)

                            val provider = ComponentName(this@MainActivity, Z3nF113IconWidgetProvider::class.java)
                            pendingWidgetResult = result
                            widgetManager.requestPinAppWidget(
                                provider,
                                null,
                                iconPinCallback(ACTION_ICON_PIN_WIDGET, 1002)
                            )

                            val timeout = Runnable { finishIconPin(shortcut = false, value = "cancelled") }
                            widgetTimeout = timeout
                            mainHandler.postDelayed(timeout, ICON_PIN_TIMEOUT_MS)
                        } catch (e: Exception) {
                            if (pendingWidgetResult != null) {
                                finishIconPin(shortcut = false, value = "error")
                            } else {
                                result.success("error")
                            }
                        }
                    }
                }
                "openWithChooser" -> {
                    val path = call.argument<String>("path") ?: ""
                    val mimeType = call.argument<String>("mimeType") ?: ""
                    // The chooser title is passed by Dart according to the “in-app language” (the app language only applies to the Flutter layer,
                    // so native code cannot read it). If empty, let the system use its own localized title.
                    val chooserTitle = call.argument<String>("title")
                    // Non-empty = the default app remembered via “Always”: open it directly by package name (no chooser).
                    // Why not let the system resolver remember the default: a bare ACTION_VIEW for video/audio/images is commonly
                    // taken over directly by the system's **preconfigured default app**, leaving the user no chance to choose a third-party app (2026-11-04).
                    val targetPackage = call.argument<String>("packageName")
                    executor.execute {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW)
                            val uri: Uri
                            if (path.startsWith("http://") || path.startsWith("https://")) {
                                // HTTP(S) URL — for remote streaming playback (players such as VLC can stream directly)
                                uri = Uri.parse(path)
                            } else if (path.startsWith("content://")) {
                                uri = Uri.parse(path)
                            } else {
                                // Local file path — converted to a content:// URI via FileProvider
                                val file = File(path)
                                if (!file.exists()) {
                                    runOnUiThread { result.error("FILE_NOT_FOUND", "File not found: $path", null) }
                                    return@execute
                                }
                                val authority = "${packageName}.fileprovider"
                                uri = FileProvider.getUriForFile(this@MainActivity, authority, file)
                                intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }

                            if (mimeType.isNotEmpty()) {
                                intent.setDataAndType(uri, mimeType)
                            } else {
                                intent.data = uri
                            }
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

                            if (!targetPackage.isNullOrEmpty()) {
                                // Remembered default app: open directly. Exceptions such as the app being uninstalled are caught below and returned as errors;
                                // Dart then falls back to the system chooser.
                                intent.setPackage(targetPackage)
                                startActivity(intent)
                            } else {
                                // Use Intent.createChooser to force the system chooser to appear
                                // It appears even when a default app is set, letting the user choose from all available apps
                                val chooser = Intent.createChooser(intent, chooserTitle).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(chooser)
                            }
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("CHOOSER_ERROR", e.message, null) }
                        }
                    }
                }
                "getOpenWithApps" -> {
                    // Query external apps that can open the given MIME type (for the in-app “Always + external” selection list).
                    // The app already declares QUERY_ALL_PACKAGES, so the full list is visible on Android 11+.
                    //
                    // issue #33 report: querying only by mimeType misses apps whose intent-filter
                    // declares a data scheme (content/file) (such as NextPlayer) —
                    // when queryIntentActivities matches, an intent without a scheme will not hit
                    // a filter that has a scheme. Here we do three queries (type only / file:// / content://)
                    // and then merge/deduplicate by package name, covering every declaration style.
                    val mimeType = call.argument<String>("mimeType") ?: ""
                    val filePath = call.argument<String>("path") ?: ""
                    executor.execute {
                        try {
                            val pm = packageManager
                            val baseType = mimeType.ifEmpty { "*/*" }
                            val queries = mutableListOf<Intent>()
                            queries.add(Intent(Intent.ACTION_VIEW).apply { type = baseType })
                            if (filePath.isNotEmpty()) {
                                queries.add(
                                    Intent(Intent.ACTION_VIEW).setDataAndType(
                                        Uri.fromFile(java.io.File(filePath)), baseType)
                                )
                                queries.add(
                                    Intent(Intent.ACTION_VIEW).setDataAndType(
                                        Uri.parse("content://z3nf113.query" + filePath), baseType)
                                )
                            }
                            val infos = LinkedHashMap<String, ResolveInfo>()
                            for (q in queries) {
                                try {
                                    for (ri in pm.queryIntentActivities(q, 0)) {
                                        infos.putIfAbsent(ri.activityInfo.packageName, ri)
                                    }
                                } catch (_: Exception) {
                                }
                            }
                            val apps = ArrayList<Map<String, Any>>()
                            // Keep only one entry per package name (the three queries above already merged/deduplicated by package name)
                            for (ri in infos.values) {
                                val pkg = ri.activityInfo.packageName
                                // Skip this app: the first item is inserted below explicitly (checked by default in the dialog)
                                if (pkg == packageName) continue
                                val label = try {
                                    ri.loadLabel(pm)?.toString()
                                } catch (_: Exception) { null } ?: pkg
                                val isSystem = (ri.activityInfo.applicationInfo.flags
                                        and ApplicationInfo.FLAG_SYSTEM) != 0
                                // Render app icons as 96 px PNGs: the Dart-side list needs to show real icons
                                // (modeled on the ES File Explorer “Choose” dialog style)
                                val iconBytes = try {
                                    val drawable = ri.loadIcon(pm)
                                    val size = 96
                                    val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
                                    val canvas = Canvas(bmp)
                                    drawable.setBounds(0, 0, size, size)
                                    drawable.draw(canvas)
                                    val bos = ByteArrayOutputStream()
                                    bmp.compress(Bitmap.CompressFormat.PNG, 100, bos)
                                    bmp.recycle()
                                    bos.toByteArray()
                                } catch (_: Exception) {
                                    null
                                }
                                apps.add(
                                    mapOf(
                                        "packageName" to pkg,
                                        "label" to label,
                                        "isSystem" to isSystem,
                                        "isSelf" to false,
                                        "icon" to (iconBytes ?: ByteArray(0)),
                                    )
                                )
                            }
                            // Third-party apps first, system apps after; sort by label within each group so common choices appear higher
                            apps.sortWith(
                                compareBy(
                                    { if (it["isSystem"] as Boolean) 1 else 0 },
                                    { (it["label"] as String).lowercase() },
                                )
                            )
                            // This app is always the first item (checked by default in the dialog) with its real app icon.
                            // ⚠️ It must be inserted after sorting; otherwise it ends up in the middle of the third-party apps.
                            val selfIcon = try {
                                val drawable = pm.getApplicationIcon(packageName)
                                val size = 96
                                val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
                                val canvas = Canvas(bmp)
                                drawable.setBounds(0, 0, size, size)
                                drawable.draw(canvas)
                                val bos = ByteArrayOutputStream()
                                bmp.compress(Bitmap.CompressFormat.PNG, 100, bos)
                                bmp.recycle()
                                bos.toByteArray()
                            } catch (_: Exception) {
                                ByteArray(0)
                            }
                            val selfLabel = try {
                                pm.getApplicationLabel(applicationInfo).toString()
                            } catch (_: Exception) {
                                "Z3nF113"
                            }
                            apps.add(
                                0,
                                mapOf(
                                    "packageName" to packageName,
                                    "label" to selfLabel,
                                    "isSystem" to false,
                                    "isSelf" to true,
                                    "icon" to selfIcon,
                                )
                            )
                            runOnUiThread { result.success(apps) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("QUERY_ERROR", e.message, null) }
                        }
                    }
                }
                "openDirectory" -> {
                    val path = call.argument<String>("path") ?: ""
                    try {
                        val intent = Intent(Intent.ACTION_VIEW)
                        val uri = Uri.parse(path)
                        intent.setDataAndType(uri, "resource/folder")
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        // Fallback: try with DocumentsContract MIME type
                        try {
                            val intent = Intent(Intent.ACTION_VIEW)
                            val uri = Uri.parse(path)
                            intent.setDataAndType(uri, DocumentsContract.Document.MIME_TYPE_DIR)
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (e2: Exception) {
                            result.error("OPEN_DIR_FAILED", "Failed to open directory: ${e2.message}", null)
                        }
                    }
                }
                "copyFile" -> {
                    val source = call.argument<String>("source") ?: ""
                    val dest = call.argument<String>("dest") ?: ""
                    executor.execute {
                        try {
                            val sourceFile = File(source)
                            val destFile = File(dest)
                            if (!destFile.parentFile?.exists()!!) {
                                destFile.parentFile?.mkdirs()
                            }
                            // Copy with the cp command; faster and more reliable than Java I/O
                            val process = ProcessBuilder("cp", source, dest).start()
                            // Use a compatible implementation instead of waitFor(long, TimeUnit): the latter is an API 26 method,
                            // and on API 25 devices it throws NoSuchMethodError, crashing the thread-pool thread.
                            val completed = waitForProcessCompat(process, 10 * 60 * 1000L)
                            if (completed && process.exitValue() == 0) {
                                runOnUiThread { result.success(true) }
                            } else {
                                process.destroyForcibly()
                                // Fall back to Java I/O
                                try {
                                    sourceFile.inputStream().use { input ->
                                        destFile.outputStream().use { output ->
                                            input.copyTo(output, 65536)
                                        }
                                    }
                                    runOnUiThread { result.success(true) }
                                } catch (e2: Exception) {
                                    e2.printStackTrace()
                                    runOnUiThread { result.error("COPY_FAILED", e2.message, null) }
                                }
                            }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("COPY_FAILED", e.message, null) }
                        }
                    }
                }
                "createZip" -> {
                    val basePath = call.argument<String>("basePath") ?: ""
                    val splitPaths = call.argument<ArrayList<String>>("splitPaths") ?: ArrayList()
                    val destPath = call.argument<String>("destPath") ?: ""
                    executor.execute {
                        try {
                            val destFile = File(destPath)
                            if (!destFile.parentFile?.exists()!!) {
                                destFile.parentFile?.mkdirs()
                            }
                            val fos = FileOutputStream(destFile)
                            val zos = ZipOutputStream(BufferedOutputStream(fos))
                            val buffer = ByteArray(65536)
                            
                            val baseFile = File(basePath)
                            if (baseFile.exists()) {
                                val entry = ZipEntry("base.apk")
                                zos.putNextEntry(entry)
                                baseFile.inputStream().use { input ->
                                    var len: Int
                                    while (input.read(buffer).also { len = it } != -1) {
                                        zos.write(buffer, 0, len)
                                    }
                                }
                                zos.closeEntry()
                            }
                            
                            for (splitPath in splitPaths) {
                                val splitFile = File(splitPath)
                                if (splitFile.exists()) {
                                    val entry = ZipEntry(splitFile.name)
                                    zos.putNextEntry(entry)
                                    splitFile.inputStream().use { input ->
                                        var len: Int
                                        while (input.read(buffer).also { len = it } != -1) {
                                            zos.write(buffer, 0, len)
                                        }
                                    }
                                    zos.closeEntry()
                                }
                            }
                            
                            zos.close()
                            fos.close()
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("ZIP_FAILED", e.message, null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/saf").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "requestSafDirectory" -> {
                    safPermissionResult = result
                    try {
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                        startActivityForResult(intent, SAF_REQUEST_CODE)
                    } catch (e: Exception) {
                        safPermissionResult = null
                        result.error("ACTIVITY_NOT_FOUND", "No application found to handle folder selection: ${e.message}", null)
                    }
                }
                // Request SAF permission and navigate to the specified path (such as Android/data)
                // Use EXTRA_INITIAL_URI so the system file picker opens directly at the target directory
                "requestSafWithInitialUri" -> {
                    safPermissionResult = result
                    try {
                        val initialDocId = call.argument<String>("initialDocId") ?: "primary:Android/data"
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                        // Set the initial URI so the system file picker opens directly at Android/data
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            val initialUri = DocumentsContract.buildDocumentUri(
                                "com.android.externalstorage.documents",
                                initialDocId
                            )
                            intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, initialUri)
                        }
                        startActivityForResult(intent, SAF_REQUEST_CODE)
                    } catch (e: Exception) {
                        safPermissionResult = null
                        result.error("ACTIVITY_NOT_FOUND", "No application found to handle folder selection: ${e.message}", null)
                    }
                }
                "listDirectory" -> {
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val pathUriStr = call.argument<String>("pathUri") ?: ""
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val targetDocId = if (pathUriStr.isNotEmpty()) {
                                DocumentsContract.getDocumentId(Uri.parse(pathUriStr))
                            } else {
                                DocumentsContract.getTreeDocumentId(rootUri)
                            }
                            
                            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(rootUri, targetDocId)
                            val resultList = mutableListOf<Map<String, Any>>()
                            
                            contentResolver.query(childrenUri, null, null, null, null)?.use { cursor ->
                                val idIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
                                val nameIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                                val mimeIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
                                val sizeIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
                                val dateIndex = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                                
                                while (cursor.moveToNext()) {
                                    val childDocId = if (idIndex != -1) cursor.getString(idIndex) else ""
                                    val childName = if (nameIndex != -1) cursor.getString(nameIndex) else "unnamed"
                                    val mimeType = if (mimeIndex != -1) cursor.getString(mimeIndex) else ""
                                    val size = if (sizeIndex != -1) cursor.getLong(sizeIndex) else 0L
                                    val modified = if (dateIndex != -1) cursor.getLong(dateIndex) else 0L
                                    
                                    val childUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, childDocId)
                                    val isDir = mimeType == DocumentsContract.Document.MIME_TYPE_DIR
                                    
                                    resultList.add(mapOf(
                                        "name" to childName,
                                        "path" to childUri.toString(),
                                        "isDirectory" to isDir,
                                        "size" to size,
                                        "modified" to modified
                                    ))
                                }
                            }
                            runOnUiThread { result.success(resultList) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("LIST_ERROR", e.message, null) }
                        }
                    }
                }
                "createDirectory" -> {
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val parentUriStr = call.argument<String>("parentUri") ?: ""
                    val name = call.argument<String>("name") ?: "New Folder"
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val parentDocId = if (parentUriStr.isNotEmpty()) {
                                DocumentsContract.getDocumentId(Uri.parse(parentUriStr))
                            } else {
                                DocumentsContract.getTreeDocumentId(rootUri)
                            }
                            val parentUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, parentDocId)
                            val newUri = DocumentsContract.createDocument(
                                contentResolver,
                                parentUri,
                                DocumentsContract.Document.MIME_TYPE_DIR,
                                name
                            )
                            runOnUiThread { result.success(newUri?.toString()) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("CREATE_ERROR", e.message, null) }
                        }
                    }
                }
                "createDocumentFile" -> {
                    // Create an empty file inside an SAF-authorized tree (equivalent to touch), for other apps
                    // in the Android/{data,obb} case where pure Shizuku (shell uid 2000) has no write permission through FUSE.
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val parentUriStr = call.argument<String>("parentUri") ?: ""
                    val name = call.argument<String>("name") ?: "file"
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val parentDocId = if (parentUriStr.isNotEmpty()) {
                                DocumentsContract.getDocumentId(Uri.parse(parentUriStr))
                            } else {
                                DocumentsContract.getTreeDocumentId(rootUri)
                            }
                            val parentUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, parentDocId)
                            val newUri = DocumentsContract.createDocument(
                                contentResolver,
                                parentUri,
                                mimeType,
                                name
                            )
                            runOnUiThread { result.success(newUri?.toString()) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("CREATE_ERROR", e.message, null) }
                        }
                    }
                }
                "delete" -> {
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val uriStr = call.argument<String>("uri") ?: ""
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val docId = DocumentsContract.getDocumentId(Uri.parse(uriStr))
                            val docUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, docId)
                            val deleted = DocumentsContract.deleteDocument(contentResolver, docUri)
                            runOnUiThread { result.success(deleted) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("DELETE_ERROR", e.message, null) }
                        }
                    }
                }
                "downloadFile" -> {
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val uriStr = call.argument<String>("uri") ?: ""
                    val localPath = call.argument<String>("localPath") ?: ""
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val docId = DocumentsContract.getDocumentId(Uri.parse(uriStr))
                            val docUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, docId)
                            
                            val file = File(localPath)
                            file.parentFile?.mkdirs()
                            
                            contentResolver.openInputStream(docUri)?.use { inputStream ->
                                FileOutputStream(file).use { outputStream ->
                                    inputStream.copyTo(outputStream)
                                }
                            }
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("DOWNLOAD_ERROR", e.message, null) }
                        }
                    }
                }
                "downloadSaf" -> {
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val uriStr = call.argument<String>("uri") ?: ""
                    val localPath = call.argument<String>("localPath") ?: ""
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val docId = DocumentsContract.getDocumentId(Uri.parse(uriStr))
                            val docUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, docId)
                            val localFile = File(localPath)
                            // Recursive download: copy file bytes directly, and recurse into directory children (any depth).
                            // Used under pure Shizuku to compress source files located inside another app's Android/{data,obb}
                            // — dart:io cannot read the contents, so ContentResolver must be used.
                            fun recurse(cr: ContentResolver, baseUri: Uri, nodeDocId: String, outFile: File) {
                                val nodeUri = DocumentsContract.buildDocumentUriUsingTree(baseUri, nodeDocId)
                                val cursor = cr.query(nodeUri, arrayOf(
                                    DocumentsContract.Document.COLUMN_MIME_TYPE,
                                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
                                ), null, null, null)
                                cursor?.use { c ->
                                    if (c.moveToFirst()) {
                                        val mime = c.getString(0) ?: ""
                                        val name = c.getString(1) ?: outFile.name
                                        if (DocumentsContract.Document.MIME_TYPE_DIR == mime) {
                                            outFile.mkdirs()
                                            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(baseUri, nodeDocId)
                                            val childCursor = cr.query(childrenUri, arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID), null, null, null)
                                            childCursor?.use { cc ->
                                                while (cc.moveToNext()) {
                                                    val childDocId = cc.getString(0)
                                                    var childName = childDocId
                                                    val childUri = DocumentsContract.buildDocumentUriUsingTree(baseUri, childDocId)
                                                    val nameCursor = cr.query(childUri, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)
                                                    nameCursor?.use { nc -> if (nc.moveToFirst()) childName = nc.getString(0) ?: childDocId }
                                                    recurse(cr, baseUri, childDocId, File(outFile, childName))
                                                }
                                            }
                                        } else {
                                            outFile.parentFile?.mkdirs()
                                            cr.openInputStream(nodeUri)?.use { input ->
                                                FileOutputStream(outFile).use { output -> input.copyTo(output) }
                                            }
                                        }
                                    }
                                }
                            }
                            recurse(contentResolver, rootUri, docId, localFile)
                            runOnUiThread { result.success(true) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("DOWNLOAD_ERROR", e.message, null) }
                        }
                    }
                }
                "uploadFile" -> {
                    val rootUriStr = call.argument<String>("rootUri") ?: ""
                    val parentUriStr = call.argument<String>("parentUri") ?: ""
                    val localPath = call.argument<String>("localPath") ?: ""
                    val fileName = call.argument<String>("fileName") ?: "file"
                    executor.execute {
                        try {
                            val rootUri = Uri.parse(rootUriStr)
                            val parentDocId = if (parentUriStr.isNotEmpty()) {
                                DocumentsContract.getDocumentId(Uri.parse(parentUriStr))
                            } else {
                                DocumentsContract.getTreeDocumentId(rootUri)
                            }
                            val parentUri = DocumentsContract.buildDocumentUriUsingTree(rootUri, parentDocId)
                            
                            val ext = fileName.substringAfterLast(".", "")
                            val mimeType = if (ext.isNotEmpty()) {
                                MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext.lowercase()) ?: "application/octet-stream"
                            } else {
                                "application/octet-stream"
                            }
                            
                            val docUri = DocumentsContract.createDocument(
                                contentResolver,
                                parentUri,
                                mimeType,
                                fileName
                            )
                            
                            if (docUri != null) {
                                val file = File(localPath)
                                contentResolver.openOutputStream(docUri)?.use { outputStream ->
                                    file.inputStream().use { inputStream ->
                                        inputStream.copyTo(outputStream)
                                    }
                                }
                                runOnUiThread { result.success(true) }
                            } else {
                                runOnUiThread { result.error("UPLOAD_ERROR", "Failed to create document in tree", null) }
                            }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("UPLOAD_ERROR", e.message, null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/gesture_exclusion").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            if (call.method == "setSystemGestureExclusionRects") {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val rectsArg = call.argument<List<Map<String, Int>>>("rects")
                    val exclusionRects = mutableListOf<android.graphics.Rect>()
                    if (rectsArg != null) {
                        for (r in rectsArg) {
                            val left = r["left"] ?: 0
                            val top = r["top"] ?: 0
                            val right = r["right"] ?: 0
                            val bottom = r["bottom"] ?: 0
                            exclusionRects.add(android.graphics.Rect(left, top, right, bottom))
                        }
                    }
                    runOnUiThread {
                        try {
                            window.decorView.systemGestureExclusionRects = exclusionRects
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("ERROR", e.message, null)
                        }
                    }
                } else {
                    result.success(false)
                }
            } else {
                result.notImplemented()
            }
        }

        val ftpServiceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/ftp_service")
        FtpForegroundService.timeoutChannel = ftpServiceChannel
        ftpServiceChannel.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "startFtpService" -> {
                    val ip = call.argument<String>("ip") ?: "127.0.0.1"
                    val port = call.argument<Int>("port") ?: 9999
                    val title = call.argument<String>("title") ?: "Z3nF113 FTP Server"
                    val contentText = call.argument<String>("contentText") ?: "Running at ftp://$ip:$port"
                    try {
                        val intent = Intent(this, FtpForegroundService::class.java).apply {
                            putExtra("ip", ip)
                            putExtra("port", port)
                            putExtra("title", title)
                            putExtra("contentText", contentText)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("START_FAILED", e.message, null)
                    }
                }
                "stopFtpService" -> {
                    try {
                        val intent = Intent(this, FtpForegroundService::class.java)
                        stopService(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("STOP_FAILED", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Real-time monitoring of in-place encrypted directories (new files are auto-encrypted): Dart sends the watch list,
        // and native FileObserver events are sent back to Dart via CryptWatchForegroundService.eventChannel.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/crypt_watch").apply {
            CryptWatchForegroundService.eventChannel = this
            setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
                when (call.method) {
                    "start" -> {
                        val paths = call.argument<List<String>>("paths") ?: emptyList()
                        val pendingPaths =
                            call.argument<List<String>>("pendingPaths") ?: emptyList()
                        val title = call.argument<String>("title") ?: "Z3nF113 Auto Encrypt"
                        val contentText = call.argument<String>("contentText") ?: "Protecting encrypted directory"
                        try {
                            val intent = Intent(this@MainActivity, CryptWatchForegroundService::class.java).apply {
                                putExtra("action", "start")
                                putExtra("paths", paths.toTypedArray())
                                putExtra("pendingPaths", pendingPaths.toTypedArray())
                                putExtra("title", title)
                                putExtra("contentText", contentText)
                            }
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                startForegroundService(intent)
                            } else {
                                startService(intent)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("START_FAILED", e.message, null)
                        }
                    }
                    "stop" -> {
                        try {
                            val intent = Intent(this@MainActivity, CryptWatchForegroundService::class.java).apply {
                                putExtra("action", "stop")
                            }
                            startService(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("STOP_FAILED", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }

        val webSharingChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/web_sharing_service")
        WebSharingForegroundService.timeoutChannel = webSharingChannel
        webSharingChannel.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "startWebSharingService" -> {
                    val url = call.argument<String>("url") ?: "http://127.0.0.1:8080"
                    val title = call.argument<String>("title") ?: "Z3nF113 Local Web Share"
                    val contentText = call.argument<String>("contentText") ?: "Running at $url"
                    try {
                        val intent = Intent(this, WebSharingForegroundService::class.java).apply {
                            putExtra("url", url)
                            putExtra("title", title)
                            putExtra("contentText", contentText)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("START_FAILED", e.message, null)
                    }
                }
                "stopWebSharingService" -> {
                    try {
                        val intent = Intent(this, WebSharingForegroundService::class.java)
                        stopService(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("STOP_FAILED", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/permissions").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "openManageExternalStorageSettings" -> {
                    try {
                        // Jump directly to this app's All files access permission details page
                        // Use ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION + a package URI,
                        // rather than ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION (which shows the list of all apps)
                        val intent = Intent(
                            android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                            Uri.parse("package:${packageName}")
                        ).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        // Fallback 1: open the all-apps list page
                        try {
                            val intent = Intent(android.provider.Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (e2: Exception) {
                            // Fallback 2: open the app details settings page
                            try {
                                val intent = Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                    data = Uri.parse("package:${packageName}")
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(intent)
                                result.success(true)
                            } catch (ex: Exception) {
                                result.error("OPEN_SETTINGS_FAILED", ex.message, null)
                            }
                        }
                    }
                }
                "isManageExternalStorageGranted" -> {
                    // Check the permission directly with native Android APIs, bypassing permission_handler's caching issues
                    val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        android.os.Environment.isExternalStorageManager()
                    } else {
                        // Android 10 and below do not need MANAGE_EXTERNAL_STORAGE
                        true
                    }
                    result.success(granted)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/smb").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            val smb = SmbService.instance
            executor.execute {
                try {
                    when (call.method) {
                        "connect" -> {
                            val host = call.argument<String>("host") ?: ""
                            val port = call.argument<Int>("port") ?: 445
                            val username = call.argument<String>("username") ?: ""
                            val password = call.argument<String>("password") ?: ""
                            val domain = call.argument<String>("domain") ?: ""
                            // Per-connection SOCKS5 proxy (to reach SMB servers on a virtual private network)
                            val proxyHost = call.argument<String>("proxyHost")
                            val proxyPort = call.argument<Int>("proxyPort")
                            val proxyUsername = call.argument<String>("proxyUsername")
                            val proxyPassword = call.argument<String>("proxyPassword")
                            val sessionId = smb.connect(
                                host, port, username, password, domain,
                                proxyHost = proxyHost, proxyPort = proxyPort,
                                proxyUsername = proxyUsername, proxyPassword = proxyPassword,
                            )
                            runOnUiThread { result.success(sessionId) }
                        }
                        "listDirectory" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: "/"
                            val forceRefresh = call.argument<Boolean>("forceRefresh") ?: false
                            val items = smb.listDirectory(sessionId, path, forceRefresh)
                            runOnUiThread { result.success(items) }
                        }
                        "createDirectory" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: ""
                            val res = smb.createDirectory(sessionId, path)
                            runOnUiThread { result.success(res) }
                        }
                        // Share-enumeration forensics (issue #55): when the root directory is empty, the Dart side takes this
                        // text, writes it to disk, and uploads it as a feedback attachment. Reads memory only; does not trigger enumeration.
                        "getShareEnumDiag" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val diag = smb.shareEnumDiag(sessionId)
                            runOnUiThread { result.success(diag) }
                        }
                        "createFile" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: ""
                            val res = smb.createFile(sessionId, path)
                            runOnUiThread { result.success(res) }
                        }
                        "delete" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: ""
                            val isDir = call.argument<Boolean>("isDir") ?: false
                            val res = smb.delete(sessionId, path, isDir)
                            runOnUiThread { result.success(res) }
                        }
                        "rename" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val oldPath = call.argument<String>("oldPath") ?: ""
                            val newPath = call.argument<String>("newPath") ?: ""
                            val res = smb.rename(sessionId, oldPath, newPath)
                            runOnUiThread { result.success(res) }
                        }
                        "downloadFile" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val localPath = call.argument<String>("localPath") ?: ""
                            val res = smb.downloadFile(sessionId, remotePath, localPath)
                            runOnUiThread { result.success(res) }
                        }
                        "downloadRange" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val localPath = call.argument<String>("localPath") ?: ""
                            val startByte = (call.argument<Number>("startByte") ?: 0).toLong()
                            val length = (call.argument<Number>("length") ?: 0).toLong()
                            val res = smb.downloadRange(sessionId, remotePath, localPath, startByte, length)
                            runOnUiThread { result.success(res) }
                        }
                        "uploadFile" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val localPath = call.argument<String>("localPath") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val res = smb.uploadFile(sessionId, localPath, remotePath)
                            runOnUiThread { result.success(res) }
                        }
                        "getFileSize" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val size = smb.getFileSize(sessionId, remotePath)
                            runOnUiThread { result.success(size) }
                        }
                        "cancelTransfer" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            smb.cancelTransfer(sessionId)
                            runOnUiThread { result.success(true) }
                        }
                        "resetCancel" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            smb.resetCancel(sessionId)
                            runOnUiThread { result.success(true) }
                        }
                        "getTransferProgress" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val p = smb.getTransferProgress(sessionId)
                            runOnUiThread { result.success(p) }
                        }
                        "isAlive" -> {
                            // Session liveness probe: after the app goes to the background, Dart cannot trust only its own “connected” flag;
                            // this reads the real state of the smbj Connection (SmbService.isAlive).
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val alive = smb.isAlive(sessionId)
                            runOnUiThread { result.success(alive) }
                        }
                        "disconnect" -> {
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val res = smb.disconnect(sessionId)
                            runOnUiThread { result.success(res) }
                        }
                        else -> runOnUiThread { result.notImplemented() }
                    }
                } catch (e: Throwable) {
                    e.printStackTrace()
                    // ⚠️ The Dart-side session-loss check (isRemoteConnectionLostError) relies on **error
                    // message text** matching keywords (“connection reset” / “Socket timeout”, etc.).
                    // SmbService wraps smbj exceptions in custom Exceptions everywhere, so the underlying error remains only in
                    // the cause chain — returning only e.message throws away all the key evidence, and fast-fail
                    // disconnects (RST/network switch) match no marker on the Dart side, so the automatic-reconnect branch
                    // never triggers and the remote page appears “frozen” until the app is restarted (2026-10-03 investigation
                    // conclusion: the difference between cloud-PC direct SMB and router subnet proxy was exactly this pitfall).
                    // Here the messages of the entire cause chain are flattened into message and returned together.
                    val sb = StringBuilder(e.message ?: e.toString())
                    var curCause = e.cause
                    while (curCause != null) {
                        val m = curCause.message
                        if (!m.isNullOrBlank() && sb.indexOf(m) < 0) sb.append(" <- ").append(m)
                        curCause = curCause.cause
                    }
                    runOnUiThread { result.error("SMB_ERROR", sb.toString(), null) }
                }
            }
        }

        // Native SSH/SFTP channel (JSch, hardware-accelerated encryption/decryption)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/sftpNative").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            val ssh = SshSftpService.instance
            // Inject a private directory for TOFU known_hosts (records the host fingerprint on first use, then prevents MITM)
            if (ssh.appFilesDir == null) {
                ssh.appFilesDir = applicationContext.filesDir
            }
            executor.execute {
                try {
                    when (call.method) {
                        "connect" -> {
                            val host = call.argument<String>("host") ?: ""
                            val port = call.argument<Int>("port") ?: 22
                            val username = call.argument<String>("username") ?: ""
                            val password = call.argument<String>("password") ?: ""
                            val sshKeyPath = call.argument<String>("sshKeyPath")
                            val sshKeyPassword = call.argument<String>("sshKeyPassword")
                            // Per-connection SOCKS5 proxy (to reach SFTP servers on a virtual private network).
                            val proxyHost = call.argument<String>("proxyHost")
                            val proxyPort = call.argument<Int>("proxyPort")
                            val proxyUsername = call.argument<String>("proxyUsername")
                            val proxyPassword = call.argument<String>("proxyPassword")
                            val id = ssh.connect(
                                host, port, username, password, sshKeyPath, sshKeyPassword,
                                proxyHost = proxyHost, proxyPort = proxyPort,
                                proxyUsername = proxyUsername, proxyPassword = proxyPassword,
                            )
                            runOnUiThread { result.success(id) }
                        }
                        "listDirectory" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: "/"
                            val forceRefresh = call.argument<Boolean>("forceRefresh") ?: false
                            val items = ssh.listDirectory(id, path, forceRefresh)
                            runOnUiThread { result.success(items) }
                        }
                        "createDirectory" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: ""
                            ssh.createDirectory(id, path)
                            runOnUiThread { result.success(true) }
                        }
                        "createFile" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: ""
                            ssh.createFile(id, path)
                            runOnUiThread { result.success(true) }
                        }
                        "delete" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val path = call.argument<String>("path") ?: ""
                            val isDir = call.argument<Boolean>("isDir") ?: false
                            ssh.delete(id, path, isDir)
                            runOnUiThread { result.success(true) }
                        }
                        "rename" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val oldPath = call.argument<String>("oldPath") ?: ""
                            val newPath = call.argument<String>("newPath") ?: ""
                            ssh.rename(id, oldPath, newPath)
                            runOnUiThread { result.success(true) }
                        }
                        "downloadFile" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val localPath = call.argument<String>("localPath") ?: ""
                            val ok = ssh.downloadFile(id, remotePath, localPath)
                            runOnUiThread { result.success(ok) }
                        }
                        "downloadRange" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val localPath = call.argument<String>("localPath") ?: ""
                            val startByte = (call.argument<Number>("startByte") ?: 0).toLong()
                            val length = (call.argument<Number>("length") ?: 0).toLong()
                            ssh.downloadRange(id, remotePath, localPath, startByte, length)
                            runOnUiThread { result.success(true) }
                        }
                        "uploadFile" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val localPath = call.argument<String>("localPath") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val ok = ssh.uploadFile(id, localPath, remotePath)
                            runOnUiThread { result.success(ok) }
                        }
                        "isAlive" -> {
                            // Session liveness probe: after the app goes to the background, Dart cannot trust only its own “connected” flag;
                            // this reads the real state of the JSch Session (SshSftpService.isAlive).
                            val sessionId = call.argument<String>("sessionId") ?: ""
                            val alive = ssh.isAlive(sessionId)
                            runOnUiThread { result.success(alive) }
                        }
                        "getFileSize" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val remotePath = call.argument<String>("remotePath") ?: ""
                            val size = ssh.getFileSize(id, remotePath)
                            runOnUiThread { result.success(size) }
                        }
                        "getProgress" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            val p = ssh.getProgress(id)
                            runOnUiThread { result.success(p) }
                        }
                        "cancelTransfer" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            ssh.cancelTransfer(id)
                            runOnUiThread { result.success(true) }
                        }
                        "resetCancel" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            ssh.resetCancel(id)
                            runOnUiThread { result.success(true) }
                        }
                        "disconnect" -> {
                            val id = call.argument<String>("sessionId") ?: ""
                            ssh.disconnect(id)
                            runOnUiThread { result.success(true) }
                        }
                        else -> runOnUiThread { result.notImplemented() }
                    }
                } catch (e: Throwable) {
                    e.printStackTrace()
                    runOnUiThread { result.error("SSH_ERROR", e.message ?: e.toString(), null) }
                }
            }
        }

        // Desktop lyrics overlay service
        DesktopLyricService.register(this, flutterEngine.dartExecutor.binaryMessenger)

        // Quick-share WiFi Direct (P2P) native wrapper: device discovery/connection/GO IP
        QuickTransferP2pPlugin.register(this, flutterEngine.dartExecutor.binaryMessenger)

        // Full-screen video edge-to-edge: extend the video into the system gesture-navigation area, removing the fixed black bar on the left.
        // Normal pages still rely on Flutter SafeArea for insets; this is enabled only for full-screen video.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/edge_to_edge").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            try {
                val window = window
                if (call.method == "enable") {
                    // Key point: allow the window to extend into the notch/cutout area. In landscape, the default mode
                    // forces letterboxing (leaving a black strip along the entire camera side), and the black bar is drawn outside the window,
                    // so neither FLAG_LAYOUT_NO_LIMITS nor setDecorFitsSystemWindows can override it;
                    // cutout mode must be set explicitly to fill the screen.
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        val attrs = window.attributes
                        attrs.layoutInDisplayCutoutMode =
                            android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                        window.attributes = attrs
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        // Android 11+: WindowInsetsController controls behavior
                        window.setDecorFitsSystemWindows(false)
                        val controller = window.insetsController
                        if (controller != null) {
                            controller.systemBarsBehavior =
                                android.view.WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                        }
                    } else {
                        @Suppress("DEPRECATION")
                        val flags = (
                            android.view.WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                                or android.view.WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                                or android.view.WindowManager.LayoutParams.FLAG_TRANSLUCENT_NAVIGATION
                            )
                        @Suppress("DEPRECATION")
                        window.addFlags(flags)
                    }
                    result.success(true)
                } else if (call.method == "disable") {
                    // Exit full screen: restore default cutout handling (hand it back to the system).
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        val attrs = window.attributes
                        attrs.layoutInDisplayCutoutMode =
                            android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_DEFAULT
                        window.attributes = attrs
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        window.setDecorFitsSystemWindows(true)
                    } else {
                        @Suppress("DEPRECATION")
                        window.clearFlags(
                            android.view.WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                                or android.view.WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                                or android.view.WindowManager.LayoutParams.FLAG_TRANSLUCENT_NAVIGATION,
                        )
                    }
                    result.success(true)
                } else {
                    result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("EDGE_TO_EDGE_ERROR", e.message, null)
            }
        }

        notificationsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/notifications")
        notificationsChannel?.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channelId = "z3nf113_archive_channel"
            val channelName = "Z3nF113 Archive Operations"

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(channelId, channelName, NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Shows progress of file compression and extraction"
                }
                notificationManager.createNotificationChannel(channel)
            }

            when (call.method) {
                "showProgressNotification" -> {
                    val id = call.argument<Int>("id") ?: 100
                    val title = call.argument<String>("title") ?: "Processing..."
                    val message = call.argument<String>("message") ?: ""
                    val progress = call.argument<Int>("progress") ?: 0
                    val max = call.argument<Int>("max") ?: 100
                    val indeterminate = call.argument<Boolean>("indeterminate") ?: false
                    // Notification action button labels are passed by Dart in the in-app language (native has no locale-specific resources)
                    val openLabel = call.argument<String>("openLabel") ?: "Open"
                    val cancelLabel = call.argument<String>("cancelLabel") ?: "Cancel"

                    var iconId = applicationContext.resources.getIdentifier("ic_launcher", "mipmap", packageName)
                    if (iconId == 0) {
                        iconId = android.R.drawable.ic_dialog_info
                    }

                    val cancelIntent = Intent(ACTION_CANCEL_OPERATION).apply {
                        setPackage(packageName)
                    }
                    val cancelPendingIntent = PendingIntent.getBroadcast(
                        this@MainActivity,
                        id,
                        cancelIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
                    )

                    val openIntent = Intent(this@MainActivity, MainActivity::class.java).apply {
                        flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                    }
                    val openPendingIntent = PendingIntent.getActivity(
                        this@MainActivity,
                        0,
                        openIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
                    )

                    val builder = NotificationCompat.Builder(this@MainActivity, channelId)
                        .setContentTitle(title)
                        .setContentText(message)
                        .setSmallIcon(iconId)
                        .setOngoing(progress < max)
                        .setAutoCancel(progress >= max)
                        .setContentIntent(openPendingIntent)

                    if (progress < max) {
                        builder.addAction(android.R.drawable.ic_menu_view, openLabel, openPendingIntent)
                        builder.addAction(android.R.drawable.ic_menu_close_clear_cancel, cancelLabel, cancelPendingIntent)
                    }

                    if (indeterminate) {
                        builder.setProgress(0, 0, true)
                    } else {
                        builder.setProgress(max, progress, false)
                    }

                    notificationManager.notify(id, builder.build())
                    result.success(true)
                }
                "cancelNotification" -> {
                    val id = call.argument<Int>("id") ?: 100
                    notificationManager.cancel(id)
                    result.success(true)
                }
                "checkAudioChannelStatus" -> {
                    // Check whether the audio_service notification channel is disabled
                    // Returns a Map: {"enabled": bool, "importance": int, "exists": bool}
                    // Note: must use the channel id actually created by audio_service (consistent with
                    // AudioServiceConfig.androidNotificationChannelId in main.dart and the channel
                    // created by createChannel in the fork); the old id "com.sequl.zenfile.audio"
                    // was deliberately removed by the fork, so checking it always returns exists=false and falsely reports "notifications blocked".
                    val audioChannelId = "com.n1g31.z3nf113.audio.v2"
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val channel = notificationManager.getNotificationChannel(audioChannelId)
                        if (channel == null) {
                            // Channel does not exist; audio_service may not have created it yet
                            result.success(mapOf("exists" to false, "enabled" to false, "importance" to -1))
                        } else {
                            val importance = channel.importance
                            val enabled = importance != NotificationManager.IMPORTANCE_NONE
                            result.success(mapOf("exists" to true, "enabled" to enabled, "importance" to importance))
                        }
                    } else {
                        // Android < 8.0 has no notification-channel concept; always report enabled
                        result.success(mapOf("exists" to true, "enabled" to true, "importance" to 3))
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Media/file index channel: query the system MediaStore.Files directly (the full file index table),
        // used for categories such as documents/archives/packages/downloads, avoiding full-disk recursive scans that cause jank on large storage.
        // Following mainstream file managers: their categories come from the ProtocolTypeMediaStore protocol via
        // MediaStore.Files queried by media_type, so they stay smooth on large storage and categories are always complete.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/media_store").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "queryFiles" -> {
                    executor.execute {
                        try {
                            val extensions = call.argument<List<Any>>("extensions")
                                ?.mapNotNull { it?.toString()?.lowercase() }
                                ?: emptyList()
                            val pathContains = call.argument<String>("pathContains")?.lowercase()
                            val files = queryMediaStoreFiles(extensions, pathContains)
                            runOnUiThread { result.success(files) }
                        } catch (e: Exception) {
                            e.printStackTrace()
                            runOnUiThread { result.error("MEDIASTORE_ERROR", e.message, null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Battery-optimization and wake-lock channel: prevents system sleep/process kills during background playback
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/power_manager").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "isIgnoringBatteryOptimizations" -> {
                    try {
                        val pm = getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
                        val pkg = packageName
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            result.success(pm.isIgnoringBatteryOptimizations(pkg))
                        } else {
                            result.success(true)
                        }
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "requestIgnoreBatteryOptimizations" -> {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            val intent = Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                                data = android.net.Uri.parse("package:$packageName")
                            }
                            startActivity(intent)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    } catch (e: Exception) {
                        result.error("ERROR", e.message, null)
                    }
                }
                "acquireWakeLock" -> {
                    try {
                        val pm = getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
                        val wakeLock = pm.newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "Z3nF113:AudioPlayback")
                        wakeLock.setReferenceCounted(false)
                        wakeLock.acquire()
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("ERROR", e.message, null)
                    }
                }
                "releaseWakeLock" -> {
                    // The WakeLock reference is not saved on acquire; audio_service already manages the foreground service internally
                    // This method is only a compatibility placeholder
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // APK editor channel: read/modify an APK's AndroidManifest.xml
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/apk_editor").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "readManifest" -> {
                    executor.execute {
                        try {
                            val apkPath = call.argument<String>("apkPath") ?: ""
                            val pm = applicationContext.packageManager
                            val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                pm.getPackageArchiveInfo(apkPath, PackageManager.PackageInfoFlags.of(0))
                            } else {
                                @Suppress("DEPRECATION")
                                pm.getPackageArchiveInfo(apkPath, 0)
                            }
                            if (pkgInfo == null) {
                                runOnUiThread { result.success(null) }
                                return@execute
                            }
                            val ai = pkgInfo.applicationInfo
                            val map = mutableMapOf<String, Any?>()
                            map["packageName"] = pkgInfo.packageName
                            if (ai != null) {
                                map["minSdkVersion"] = ai.minSdkVersion
                                map["targetSdkVersion"] = ai.targetSdkVersion
                            }
                            map["versionCode"] = pkgInfo.versionCode
                            map["versionName"] = pkgInfo.versionName ?: ""
                            map["permissions"] = pkgInfo.requestedPermissions?.toList() ?: emptyList<String>()
                            map["isSplitApk"] = ai?.splitSourceDirs?.isNotEmpty() == true
                            runOnUiThread { result.success(map) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("ERROR", e.message, null) }
                        }
                    }
                }
                "isApkEditorSupported" -> {
                    result.success(true)
                }
                // Batch-determine the install status of package files (so the file browser / category page can show
                // an “Installed / Not installed” badge under the package icon). Returns: path -> 1 installed / 0 not installed / -1 unknown.
                // The strict criteria (package name + version + architecture) and the full implementation are in InstallStatusResolver.kt.
                "getInstallStatus" -> {
                    executor.execute {
                        try {
                            val paths = call.argument<List<String>>("paths") ?: emptyList()
                            val pm = applicationContext.packageManager
                            val out = InstallStatusResolver.resolveAll(pm, paths)
                            runOnUiThread { result.success(out) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("ERROR", e.message, null) }
                        }
                    }
                }
                "editApk" -> {
                    executor.execute {
                        try {
                            val sourceApk = call.argument<String>("sourceApk") ?: ""
                            val outputPath = call.argument<String>("outputPath") ?: ""
                            val minSdk = call.argument<Int>("minSdkVersion")
                            val targetSdk = call.argument<Int>("targetSdkVersion")
                            val versionCode = call.argument<Int>("versionCode")
                            val versionName = call.argument<String>("versionName")

                            // Copy the APK to the output path
                            File(sourceApk).copyTo(File(outputPath), overwrite = true)

                            // Modify the manifest with aapt (requires root or system permission)
                            // Simplified version: only modify minSdk/targetSdk by repackaging
                            val modified = modifyApkManifest(
                                outputPath,
                                minSdkVersion = minSdk,
                                targetSdkVersion = targetSdk,
                                versionCode = versionCode,
                                versionName = versionName
                            )
                            if (modified) {
                                runOnUiThread { result.success(outputPath) }
                            } else {
                                runOnUiThread { result.error("EDIT_FAILED", "Unable to modify APK manifest", null) }
                            }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("ERROR", e.message, null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        // System volume sync: keeps the video player slider consistent with system volume.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/volume").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            try {
                val audioManager = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
                when (call.method) {
                    "getStreamVolume" -> {
                        val current = audioManager.getStreamVolume(android.media.AudioManager.STREAM_MUSIC).toFloat()
                        val max = audioManager.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC).toFloat()
                        val volume = if (max > 0) current / max else 0f
                        result.success(volume.toDouble())
                    }
                    "setStreamVolume" -> {
                        val volume = (call.argument<Number>("volume")?.toFloat() ?: 0f).coerceIn(0f, 1f)
                        val max = audioManager.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC)
                        val target = (volume * max).toInt()
                        audioManager.setStreamVolume(android.media.AudioManager.STREAM_MUSIC, target, 0)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("VOLUME_ERROR", e.message, null)
            }
        }

        // System volume-change events: when a hardware volume key / the system volume panel changes STREAM_MUSIC,
        // push the normalized volume (0..1) to Dart — the volume button in the audio player's bottom toolbar
        // uses it for **two-way sync** with system media volume. The receiver starts/stops with the EventChannel subscription.
        // VOLUME_CHANGED_ACTION is a protected system broadcast (only the system can send it); registering with NOT_EXPORTED
        // still receives events from the system source while blocking forgeries from other apps.
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/volume_events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                private var receiver: BroadcastReceiver? = null
                override fun onListen(args: Any?, events: EventChannel.EventSink?) {
                    receiver = object : BroadcastReceiver() {
                        // ⚠️ EXTRA_VOLUME_STREAM_TYPE is an @hide constant (not in the public SDK),
                        // so a literal must be used (AOSP: android.media.EXTRA_VOLUME_STREAM_TYPE).
                        // If the extra is missing, let it through: better to refresh the icon once too often than to miss a real volume change.
                        override fun onReceive(ctx: Context?, intent: Intent?) {
                            val type = intent?.getIntExtra(
                                "android.media.EXTRA_VOLUME_STREAM_TYPE", Int.MIN_VALUE,
                            )
                            if (type != Int.MIN_VALUE &&
                                type != android.media.AudioManager.STREAM_MUSIC
                            ) return
                            try {
                                val am =
                                    getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
                                val cur = am.getStreamVolume(android.media.AudioManager.STREAM_MUSIC).toFloat()
                                val max = am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC).toFloat()
                                if (max > 0) events?.success((cur / max).toDouble())
                            } catch (_: Exception) {
                            }
                        }
                    }
                    val filter = IntentFilter("android.media.VOLUME_CHANGED_ACTION")
                    if (android.os.Build.VERSION.SDK_INT >= 33) {
                        registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
                    } else {
                        registerReceiver(receiver, filter)
                    }
                }

                override fun onCancel(args: Any?) {
                    try {
                        receiver?.let { unregisterReceiver(it) }
                    } catch (_: Exception) {
                    }
                    receiver = null
                }
            })

        // Audio session ID: mpv's ao_audiotrack driver exposes only two options — pcm-float
        // and session-id (options_prefix=audiotrack, so the Dart-side property name is
        // audiotrack-session-id). When unset, Android assigns a separate session id to each newly created AudioTrack,
        // so software that tracks sessions or attaches audio effects (such as the root-free
        // RootlessJamesDSP) “loses its target” when playback starts or tracks change. Here we provide a system-
        // generated session id for mpv to bind when creating the AudioTrack.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.n1g31.z3nf113/audio_session").setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            try {
                when (call.method) {
                    "generateAudioSessionId" -> {
                        val audioManager = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
                        result.success(audioManager.generateAudioSessionId())
                    }
                    // Self-check: reproduce RootlessJamesDSP's “attach a silent effect to this session” action.
                    "probeEffectAttach" -> {
                        val sid = call.argument<Number>("sessionId")?.toInt() ?: -1
                        result.success(probeEffectAttach(sid))
                    }
                    // Device audio-output profile (fast-mixer frame count/native sample rate + active playback configuration)
                    "describeAudioOutput" -> result.success(describeAudioOutput())
                    // Audio-effect control-session broadcast — Android's official “player announces which session
                    // it is playing on” protocol (AudioEffect.ACTION_OPEN/CLOSE_AUDIO_EFFECT_
                    // CONTROL_SESSION). **The player must broadcast proactively** so effect apps (the system
                    // equalizer, root-free audio-effect software such as RootlessJamesDSP) can attach effects per session.
                    // See the comment on notifyEffectSession() for details.
                    "notifyEffectSession" -> {
                        val sid = call.argument<Number>("sessionId")?.toInt() ?: 0
                        val isOpen = call.argument<Boolean>("open") ?: true
                        val contentType = call.argument<Number>("contentType")?.toInt()
                            ?: android.media.audiofx.AudioEffect.CONTENT_TYPE_MUSIC
                        result.success(notifyEffectSession(sid, isOpen, contentType))
                    }
                    // Package fingerprint: proves “which build is actually running on the phone”. The version number usually does not change
                    // between two diagnostic builds, so lastUpdateTime **must** be included.
                    "buildStamp" -> {
                        val pi = packageManager.getPackageInfo(packageName, 0)
                        val stampTime = java.text.SimpleDateFormat("MM-dd HH:mm:ss", java.util.Locale.US)
                            .format(java.util.Date(pi.lastUpdateTime))
                        result.success("${pi.versionName ?: "?"}@$stampTime")
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("AUDIO_SESSION_ERROR", e.message, null)
            }
        }

        // Crash-forensics channel (implementation in CrashForensics):
        //   exportToPublicDir → export the private archive to /storage/emulated/0/Z3nF113/crash/
        //   recordDartError   → write uncaught Dart errors to disk
        //   describe          → archive summary (for diagnostic logs)
        CrashForensics.registerChannel(flutterEngine.dartExecutor.binaryMessenger, this)
    }

    /**
     * Reproduces RootlessJamesDSP's “attach a silent effect to the target audio session” action, used to
     * prove compatibility directly **on the device** (this machine is a cloud PC with no adb, so the app must gather evidence itself).
     *
     * RJ (rootless)'s decision chain: get the sid from `dumpsys media.audio_flinger` →
     * `RootlessSessionDatabase.createSession` → `MutedAudioEffectFactory.make`:
     * try `DynamicsProcessing` first, then the hidden Volume effect; **if neither can be attached**
     * it calls `onAppProblemDetected(uid)` → shows “incompatible” and calls `stopSelf()`,
     * which is exactly the screen the user captured (see RJ's app_compat_* strings).
     *
     * ⚠️ Here we only create + immediately release: **no enable, no gain change**, so it will never
     * mute normal playback. priority is 0 (instead of RJ's Int.MAX_VALUE) to **avoid seizing**
     * control that RJ already holds — seizing control makes RJ misjudge “session control lost” and actually disrupts the scene.
     */
    /**
     * Broadcasts “this app started playing audio on session [sessionId]” / “stopped playing”.
     *
     * This is Android's official **audio-effect control protocol**:
     * `AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION` is sent by the **player** when playback
     * starts, carrying `EXTRA_AUDIO_SESSION` / `EXTRA_PACKAGE_NAME` /
     * `EXTRA_CONTENT_TYPE`; when stopping, it sends the corresponding `..._CLOSE_...`. The system audio-effects panel,
     * the system equalizer, and root-free audio-effect software (RootlessJamesDSP) all rely on this broadcast to attach effects per session.
     *
     * ⚠️ Without this broadcast, effect apps can only
     * guess our session from the `dumpsys media.audio_flinger` dump; if they cannot guess it / attach to it, they declare this app “unsupported” and stop processing
     * (RootlessJamesDSP shows “Audio processing paused to prevent duplicate audio”).
     * This is the **only** protocol-level difference between this app and other players — VLC / YouTube Music /
     * Poweramp all implement it, which is why they can be processed and we cannot.
     *
     * ⚠️ Depends on a **fixed session id**: supplied to mpv's
     * `ao_audiotrack` via `audiotrack-session-id`. When using opensles (including the `auto` mode), the session id is assigned by the system,
     * so this app cannot know it and therefore cannot announce it — this is the fundamental reason why “only the AudioTrack mode can be compatible with audio-effect
     * software”.
     */
    private fun notifyEffectSession(sessionId: Int, isOpen: Boolean, contentType: Int): String {
        if (sessionId <= 0) return "skip:invalid-session($sessionId)"
        return try {
            val action = if (isOpen)
                android.media.audiofx.AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION
            else
                android.media.audiofx.AudioEffect.ACTION_CLOSE_AUDIO_EFFECT_CONTROL_SESSION
            val intent = Intent(action)
            intent.putExtra(android.media.audiofx.AudioEffect.EXTRA_AUDIO_SESSION, sessionId)
            intent.putExtra(android.media.audiofx.AudioEffect.EXTRA_PACKAGE_NAME, packageName)
            intent.putExtra(android.media.audiofx.AudioEffect.EXTRA_CONTENT_TYPE, contentType)
            sendBroadcast(intent)
            (if (isOpen) "open" else "close") + ":" + sessionId
        } catch (t: Throwable) {
            "error:" + (t.message ?: t.javaClass.simpleName)
        }
    }

    private fun probeEffectAttach(sessionId: Int): String {
        if (sessionId <= 0) return "skip:invalid-session($sessionId)"
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.P) {
            return "skip:sdk<28"
        }
        // ① RJ's first choice: DynamicsProcessing (API 28+).
        //    Note: the only public constructor is DynamicsProcessing(int audioSession);
        //    the three-argument (priority, session, config) version used by RJ is @hide and fails at Kotlin compile time.
        var dp: android.media.audiofx.DynamicsProcessing? = null
        try {
            dp = android.media.audiofx.DynamicsProcessing(sessionId)
            return "ok:DynamicsProcessing"
        } catch (t: Throwable) {
            val dyn = "fail:DynamicsProcessing:${t.javaClass.simpleName}:${t.message}"
            // ② Fallback probe: RJ's fallback is the hidden "Volume" effect
            //    (via the four-argument AudioEffect(uuid, EFFECT_TYPE_NULL, priority, session) constructor + the EFFECT_TYPE_NULL constant,
            //    both @hide and not directly callable). Equalizer belongs to the same class of “normal effects that can attach to any session”,
            //    so it is sufficient as an equivalent probe: if it attaches, the track itself allows effects.
            //    priority is 0 (not the control-seizing level) and we only create+release, without enabling or changing gain.
            var eq: Equalizer? = null
            try {
                eq = Equalizer(0, sessionId)
                return "ok:Equalizer; $dyn"
            } catch (t2: Throwable) {
                return "$dyn | fail:Equalizer:${t2.javaClass.simpleName}:${t2.message}"
            } finally {
                try {
                    eq?.release()
                } catch (_: Throwable) {
                }
            }
        } finally {
            try {
                dp?.release()
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * Device-side audio-output profile: fast-mixer frame count/native sample rate (public Android low-latency properties)
     * + the currently active playback configuration (usage / contentType / flags / isActive).
     *
     * Why it is needed: RJ attributes “cannot attach a silent effect” to fast tracks (its documentation says
     * "HW-accelerated audio playback (fast tracks)"), and the fast path has requirements on sample rate,
     * channels, and buffering; these two properties are exactly the basis for deciding whether our track landed in the fast path.
     * Note: without MODIFY_AUDIO_ROUTING, clientUid is redacted, so **do not filter by uid**;
     * instead, bring out all currently active configurations (usually only one or two at a time).
     */
    private fun describeAudioOutput(): String {
        val sb = StringBuilder()
        try {
            val am = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            sb.append("rate=")
                .append(am.getProperty(android.media.AudioManager.PROPERTY_OUTPUT_SAMPLE_RATE) ?: "?")
            sb.append(",framesPerBuffer=")
                .append(am.getProperty(android.media.AudioManager.PROPERTY_OUTPUT_FRAMES_PER_BUFFER) ?: "?")
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
                val configs = am.activePlaybackConfigurations
                sb.append(",active=").append(configs?.size ?: 0).append(": ")
                val items = ArrayList<String>()
                try {
                    configs?.forEach { c ->
                        try {
                            val attr = c.audioAttributes
                            // ⚠️ getAudioDeviceInfo() is @hide (in the audio_services
                            // module, not in framework.jar's public API) ⇒ it will definitely throw on a real device
                            // NoSuchMethodError. It must be wrapped in its **own** try: it was originally in the same expression as
                            // usage/content/flags, so one exception swallowed the entire
                            // attribute — yet usage/contentType is exactly the most useful information for deciding “whether our track is a
                            // normal track or a fast track”.
                            val dev = try {
                                if (android.os.Build.VERSION.SDK_INT >= 28)
                                    c.audioDeviceInfo?.type?.toString() ?: "?"
                                else "na"
                            } catch (_: Throwable) {
                                "unavailable"
                            }
                            items.add(
                                "usage=${attr.usage}/content=${attr.contentType}/" +
                                    "flags=0x${Integer.toHexString(attr.flags)}/dev=$dev"
                            )
                        } catch (t: Throwable) {
                            // Without MODIFY_AUDIO_ROUTING, reading the property may throw: surface the reason,
                            // otherwise “there are N active configurations but none can be listed” cannot be explained.
                            items.add("attrError=${t.javaClass.simpleName}:${t.message}")
                        }
                    }
                } catch (_: Throwable) {
                }
                sb.append(items.take(4).joinToString(" | "))
            } else {
                sb.append(",active=?")
            }
        } catch (t: Throwable) {
            sb.append("error:${t.javaClass.simpleName}:${t.message}")
        }
        return sb.toString()
    }

    /// Modify an APK's AndroidManifest.xml (simplified: use the aapt tool or binary editing).
    /// Note: a full implementation requires apktool-level binary XML parsing; this provides only the basic framework.
    private fun modifyApkManifest(
        apkPath: String,
        minSdkVersion: Int? = null,
        targetSdkVersion: Int? = null,
        versionCode: Int? = null,
        versionName: String? = null
    ): Boolean {
        // A full implementation requires:
        // 1. Unzip the APK
        // 2. Parse the binary AndroidManifest.xml (requires the apktool library)
        // 3. Modify minSdkVersion/targetSdkVersion/versionCode/versionName
        // 4. Repackage and sign
        // The current version returns false, meaning an external tool (such as MT Manager) is required
        // TODO: integrate apktool or aapt2 for full editing
        return minSdkVersion == null && targetSdkVersion == null && versionCode == null && versionName == null
    }

    // Query the system MediaStore.Files table: return all files matching the extension or whose path contains the keyword
    // (path + size + modified). The system has a prebuilt index, so results are instant, exhaustive, and complete, with no recursive disk walk.
    private fun queryMediaStoreFiles(extensions: List<String>, pathContains: String?): List<Map<String, Any>> {
        val cr = applicationContext.contentResolver
        val uri = android.provider.MediaStore.Files.getContentUri("external")
        val projection = arrayOf(
            android.provider.MediaStore.Files.FileColumns.DATA,
            android.provider.MediaStore.Files.FileColumns.SIZE,
            android.provider.MediaStore.Files.FileColumns.DATE_MODIFIED
        )
        val selectionParts = mutableListOf<String>()
        val selectionArgs = mutableListOf<String>()
        for (ext in extensions) {
            selectionParts.add("${android.provider.MediaStore.Files.FileColumns.DATA} LIKE ?")
            selectionArgs.add("%$ext")
        }
        if (!pathContains.isNullOrEmpty()) {
            selectionParts.add("${android.provider.MediaStore.Files.FileColumns.DATA} LIKE ?")
            selectionArgs.add("%$pathContains%")
        }
        val selection = if (selectionParts.isEmpty()) null else selectionParts.joinToString(" OR ")
        val args = if (selectionArgs.isEmpty()) null else selectionArgs.toTypedArray()
        val list = mutableListOf<Map<String, Any>>()
        val cursor = cr.query(uri, projection, selection, args, "${android.provider.MediaStore.Files.FileColumns.DATA} ASC")
        cursor?.use {
            val dataIdx = it.getColumnIndexOrThrow(android.provider.MediaStore.Files.FileColumns.DATA)
            val sizeIdx = it.getColumnIndex(android.provider.MediaStore.Files.FileColumns.SIZE)
            val modIdx = it.getColumnIndex(android.provider.MediaStore.Files.FileColumns.DATE_MODIFIED)
            while (it.moveToNext()) {
                val path = it.getString(dataIdx) ?: continue
                val size = if (sizeIdx >= 0 && !it.isNull(sizeIdx)) it.getLong(sizeIdx) else 0L
                val modified = if (modIdx >= 0 && !it.isNull(modIdx)) it.getLong(modIdx) * 1000L else 0L
                list.add(mapOf("path" to path, "size" to size, "modified" to modified))
            }
        }
        return list
    }

    private fun installSplitApks(apkPaths: List<String>, result: MethodChannel.Result) {
        executor.execute {
            try {
                val pm = packageManager
                val packageInstaller = pm.packageInstaller
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                
                val sessionId = packageInstaller.createSession(params)
                val session = packageInstaller.openSession(sessionId)
                
                for (path in apkPaths) {
                    val file = File(path)
                    if (!file.exists()) continue
                    val name = file.name
                    val size = file.length()
                    
                    val out = session.openWrite(name, 0, size)
                    file.inputStream().use { input ->
                        input.copyTo(out)
                    }
                    session.fsync(out)
                    out.close()
                }
                
                // Create a status intent
                val intent = Intent("com.n1g31.z3nf113.INSTALL_STATUS")
                val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                } else {
                    PendingIntent.FLAG_UPDATE_CURRENT
                }
                val pendingIntent = PendingIntent.getBroadcast(this, sessionId, intent, flags)
                
                session.commit(pendingIntent.intentSender)
                session.close()
                
                runOnUiThread { result.success(true) }
            } catch (e: Exception) {
                e.printStackTrace()
                runOnUiThread { result.error("INSTALL_ERROR", e.message, null) }
            }
        }
    }

    private fun getInstalledApps(includeSystem: Boolean): List<Map<String, Any>> {
        val pm = packageManager
        val apps = pm.getInstalledApplications(PackageManager.GET_META_DATA)
        val resultList = mutableListOf<Map<String, Any>>()
        
        val hasUsageStats = isUsageStatsPermissionGranted()
        var storageStatsManager: StorageStatsManager? = null
        var storageUuid: java.util.UUID? = null
        var user: android.os.UserHandle? = null

        if (hasUsageStats && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                storageStatsManager = getSystemService(Context.STORAGE_STATS_SERVICE) as? StorageStatsManager
                storageUuid = StorageManager.UUID_DEFAULT
                user = Process.myUserHandle()
            } catch (e: Exception) {}
        }

        for (appInfo in apps) {
            val isSystem = (appInfo.flags and ApplicationInfo.FLAG_SYSTEM) != 0
            if (!includeSystem && isSystem) {
                continue
            }
            
            val packageName = appInfo.packageName
            val apkFile = File(appInfo.sourceDir)
            val apkSize = if (apkFile.exists()) apkFile.length() else 0L
            
            var totalSize = apkSize
            if (storageStatsManager != null && storageUuid != null && user != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                try {
                    val stats = storageStatsManager.queryStatsForPackage(storageUuid, packageName, user)
                    totalSize = stats.appBytes + stats.dataBytes + stats.cacheBytes
                } catch (e: Exception) {}
            }
            
            val appName = appInfo.loadLabel(pm).toString()
            
            var versionName = ""
            var installTime = 0L
            try {
                val pkgInfo = pm.getPackageInfo(packageName, 0)
                versionName = pkgInfo.versionName ?: ""
                installTime = pkgInfo.firstInstallTime
            } catch (e: Exception) {}

            val splitDirs = appInfo.splitSourceDirs?.toList() ?: emptyList<String>()
            val appMap = mapOf(
                "name" to appName,
                "packageName" to packageName,
                "version" to versionName,
                "apkSize" to totalSize,
                "isSystem" to isSystem,
                "installTime" to installTime,
                "sourceDir" to appInfo.sourceDir,
                "splitSourceDirs" to splitDirs
            )
            resultList.add(appMap)
        }
        return resultList
    }

    /**
     * Decode a media thumbnail and encode it as JPEG bytes; returns null on failure.
     *
     * ## Why we cannot just use `getFrameAtTime`
     *
     * `getFrameAtTime` returns a **full-resolution frame**: one 1080p frame = 1920×1080×4 = **8.3 MB**,
     * 4K = 3840×2160×4 = **33 MB**. The old implementation first fetched a full-resolution frame, then called `createScaledBitmap`
     * to scale it down to 300, and **the original bitmap was never `recycle()`d and could only be freed by GC** ⇒
     * A single call net-leaks one full-size bitmap. A dozen concurrent calls means hundreds of MB on the native heap —
     * this is one of the direct sources of the historical `RssHwmKb ≈ 1.2 GB`.
     *
     * Now:
     * * **API 27+** uses `getScaledFrameAtTime`, and **the decoder outputs directly at the target size**,
     *   so a full-resolution frame is never allocated; the target size is derived from the video's own width and height,
     *   **preserving the original aspect ratio**.
     * * **API 24–26** lack this API and fall back to the full-resolution path, but explicitly `recycle()` the original bitmap.
     * * Embedded audio covers use `inSampleSize` **downsampled decoding**, so the whole image never enters memory.
     */
    private fun decodeThumbnailBytes(filePath: String, isVideo: Boolean): ByteArray? {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(filePath)
            val bitmap: Bitmap? = if (isVideo) {
                decodeVideoFrame(retriever)
            } else {
                val embedded = retriever.embeddedPicture
                if (embedded == null) null else decodeSampled(embedded, thumbMaxSize)
            }
            if (bitmap == null) return null
            try {
                val stream = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.JPEG, 80, stream)
                return stream.toByteArray()
            } finally {
                // Recycle immediately after use: bitmaps are native-heap objects, and the thumbnail layer does not need to keep it.
                bitmap.recycle()
            }
        } finally {
            retriever.release()
        }
    }

    /** Extract one video frame and scale it to [thumbMaxSize]. */
    private fun decodeVideoFrame(retriever: MediaMetadataRetriever): Bitmap? {
        val w = retriever.extractMetadata(
            MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH
        )?.toIntOrNull() ?: 0
        val h = retriever.extractMetadata(
            MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT
        )?.toIntOrNull() ?: 0
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            // API 27+: **decode directly** at the target width/height, without allocating a full-resolution frame.
            // Width/height are derived from the video's own ratio to avoid the width/height constraints of getScaledFrameAtTime
            // distorting the image.
            val tw: Int
            val th: Int
            if (w > 0 && h > 0) {
                val scale = thumbMaxSize.toFloat() / maxOf(w, h)
                tw = (w * scale).toInt().coerceAtLeast(1)
                th = (h * scale).toInt().coerceAtLeast(1)
            } else {
                tw = thumbMaxSize
                th = thumbMaxSize
            }
            val scaled: Bitmap? = try {
                retriever.getScaledFrameAtTime(
                    1000000,
                    MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    tw,
                    th,
                )
            } catch (e: Throwable) {
                null
            }
            if (scaled != null) return scaled
            // Fallback: on some devices/codecs, `getScaledFrameAtTime` throws or returns null.
            // Here we fall back to the old path of “full-resolution frame + immediate scale + immediate recycle”,
            // ensuring thumbnails **never disappear entirely because of the optimization** (if the old implementation could produce one, this must too).
            val full: Bitmap? = try {
                retriever.getFrameAtTime(
                    1000000,
                    MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                )
            } catch (e2: Throwable) {
                null
            }
            if (full == null) return null
            return scaleAndRecycle(full, thumbMaxSize)
        }
        // API 24–26: only full-resolution frames are available — scale immediately and **recycle the original**,
        // instead of leaving the 8–33 MB original for the GC as the old implementation did.
        val full = retriever.getFrameAtTime(
            1000000,
            MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
        ) ?: return null
        return scaleAndRecycle(full, thumbMaxSize)
    }

    /** Scale to the longest edge [maxSize] and **immediately recycle** the original (up to 33 MB; do not wait for GC). */
    private fun scaleAndRecycle(src: Bitmap, maxSize: Int): Bitmap {
        if (src.width <= maxSize && src.height <= maxSize) return src
        val scale = maxSize.toFloat() / maxOf(src.width, src.height)
        val scaled = Bitmap.createScaledBitmap(
            src,
            (src.width * scale).toInt().coerceAtLeast(1),
            (src.height * scale).toInt().coerceAtLeast(1),
            true,
        )
        if (scaled !== src) src.recycle()
        return scaled
    }

    /** **Downsampled decoding** at [maxSize] (do not decode the whole image first and then shrink it). */
    private fun decodeSampled(bytes: ByteArray, maxSize: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (bounds.outWidth / (sample * 2) >= maxSize &&
            bounds.outHeight / (sample * 2) >= maxSize
        ) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
    }

    private fun getAppIcon(packageName: String): ByteArray? {
        return try {
            val pm = packageManager
            val iconDrawable = pm.getApplicationIcon(packageName)
            val bitmap = when (iconDrawable) {
                is BitmapDrawable -> iconDrawable.bitmap
                else -> {
                    val width = iconDrawable.intrinsicWidth.coerceAtLeast(1)
                    val height = iconDrawable.intrinsicHeight.coerceAtLeast(1)
                    val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    val canvas = Canvas(bitmap)
                    iconDrawable.setBounds(0, 0, canvas.width, canvas.height)
                    iconDrawable.draw(canvas)
                    bitmap
                }
            }
            val stream = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)
            stream.toByteArray()
        } catch (e: Exception) {
            null
        }
    }

    /**
     * Strip the sequence suffix appended by IMs (QQ / WeChat / TIM): `app.xapk.1` → `app.xapk`.
     * The rules are identical to Dart-side `lib/core/im_suffix.dart`: a trailing 1–4 digit pure number, no leading zero,
     * and only strip it when an extension already precedes the dot (`.001` split volumes / `README.1` are left alone).
     */
    private fun stripImAppendedSuffix(path: String): String {
        val dot = path.lastIndexOf('.')
        if (dot <= 0 || dot == path.length - 1) return path
        val tail = path.substring(dot + 1)
        if (tail.length > 4) return path
        if (tail[0] == '0') return path
        if (!tail.all { it in '0'..'9' }) return path
        if (!path.substring(0, dot).contains('.')) return path
        return path.substring(0, dot)
    }

    // Package install-status detection has moved to InstallStatusResolver.kt (strict criteria: package name + version + architecture).

    private fun getApkIcon(apkPath: String): ByteArray? {
        // Bundles (.xapk/.apks/.apkm) are routed by extension to the “extract icon.png / base.apk” branch;
        // when an IM renames it to `app.xapk.1`, that detection fails → it falls into the content-based zip parsing branch → no icon is found.
        val lowerPath = stripImAppendedSuffix(apkPath.lowercase())
        if (lowerPath.endsWith(".xapk") || lowerPath.endsWith(".apks") || lowerPath.endsWith(".apkm")) {
            return try {
                val zipFile = java.util.zip.ZipFile(apkPath)
                var iconBytes: ByteArray? = null
                
                // For XAPK, look for icon.png/icon.webp first
                if (lowerPath.endsWith(".xapk")) {
                    val entries = zipFile.entries()
                    while (entries.hasMoreElements()) {
                        val entry = entries.nextElement()
                        if (entry.name.equals("icon.png", ignoreCase = true) || 
                            entry.name.equals("icon.webp", ignoreCase = true)) {
                            val stream = zipFile.getInputStream(entry)
                            val outStream = ByteArrayOutputStream()
                            val buffer = ByteArray(1024)
                            var length: Int
                            while (stream.read(buffer).also { length = it } != -1) {
                                outStream.write(buffer, 0, length)
                            }
                            iconBytes = outStream.toByteArray()
                            stream.close()
                            break
                        }
                    }
                }
                
                // If icon is not found, extract base.apk or the first/largest apk
                if (iconBytes == null) {
                    var apkEntry: java.util.zip.ZipEntry? = null
                    val entries = zipFile.entries()
                    var maxApkSize = 0L
                    
                    while (entries.hasMoreElements()) {
                        val entry = entries.nextElement()
                        if (entry.name.endsWith(".apk", ignoreCase = true)) {
                            // base.apk is preferred, otherwise take largest apk
                            if (entry.name.equals("base.apk", ignoreCase = true) || 
                                entry.name.split("/").last().equals("base.apk", ignoreCase = true)) {
                                apkEntry = entry
                                break
                            } else if (entry.size > maxApkSize) {
                                apkEntry = entry
                                maxApkSize = entry.size
                            }
                        }
                    }
                    
                    if (apkEntry != null) {
                        val tempFile = java.io.File.createTempFile("temp_base", ".apk", cacheDir)
                        val stream = zipFile.getInputStream(apkEntry)
                        val outStream = java.io.FileOutputStream(tempFile)
                        val buffer = ByteArray(4096)
                        var length: Int
                        while (stream.read(buffer).also { length = it } != -1) {
                            outStream.write(buffer, 0, length)
                        }
                        outStream.close()
                        stream.close()
                        
                        iconBytes = getApkIconFromPath(tempFile.absolutePath)
                        tempFile.delete()
                    }
                }
                zipFile.close()
                iconBytes
            } catch (e: Exception) {
                null
            }
        }
        return getApkIconFromPath(apkPath)
    }

    private fun getApkIconFromPath(apkPath: String): ByteArray? {
        return try {
            val pm = packageManager
            val info = pm.getPackageArchiveInfo(apkPath, 0)
            if (info != null) {
                val appInfo = info.applicationInfo
                if (appInfo != null) {
                    appInfo.sourceDir = apkPath
                    appInfo.publicSourceDir = apkPath
                    val iconDrawable = appInfo.loadIcon(pm)
                    val bitmap = when (iconDrawable) {
                        is BitmapDrawable -> iconDrawable.bitmap
                        else -> {
                            val width = iconDrawable.intrinsicWidth.coerceAtLeast(1)
                            val height = iconDrawable.intrinsicHeight.coerceAtLeast(1)
                            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                            val canvas = Canvas(bitmap)
                            iconDrawable.setBounds(0, 0, canvas.width, canvas.height)
                            iconDrawable.draw(canvas)
                            bitmap
                        }
                    }
                    val stream = ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)
                    stream.toByteArray()
                } else {
                    null
                }
            } else {
                null
            }
        } catch (e: Exception) {
            null
        }
    }

    /**
     * Hardcoded fallback aliases (one-to-one with the activity-alias entries in AndroidManifest.xml).
     *
     * Used as a union with [declaredLauncherAliases]: dynamic enumeration depends on what PackageManager returns,
     * and a few ROMs may not list disabled components; only merging both is truly robust.
     */
    private fun legacyIconAliases(): List<String> = listOf(
        "com.n1g31.z3nf113.MainActivityDefault",
        "com.n1g31.z3nf113.MainActivityClassic2",
        "com.n1g31.z3nf113.MainActivityClassic3",
        "com.n1g31.z3nf113.MainActivityClassic4",
        "com.n1g31.z3nf113.MainActivityCyberpunk",
        "com.n1g31.z3nf113.MainActivityGlassmorphism",
        "com.n1g31.z3nf113.MainActivity3DGradient",
        "com.n1g31.z3nf113.MainActivityGlossyBlue",
        "com.n1g31.z3nf113.MainActivityPaperGray",
        "com.n1g31.z3nf113.MainActivityMetalFrost",
        "com.n1g31.z3nf113.MainActivityBlueFolder",
        "com.n1g31.z3nf113.MainActivityBlueFolderWhite",
        "com.n1g31.z3nf113.MainActivityBlueFolderGradient",
        "com.n1g31.z3nf113.MainActivityDeepBlueGold",
        "com.n1g31.z3nf113.MainActivitySunsetZf",
        "com.n1g31.z3nf113.MainActivityBlueGold",
        "com.n1g31.z3nf113.MainActivityOriginal",
        "com.n1g31.z3nf113.MainActivityM3Expressive",
        "com.n1g31.z3nf113.MainActivityMinimalFlat",
        "com.n1g31.z3nf113.MainActivityNeumorphism"
    )

    /**
     * Dynamically enumerate all activity-alias entries declared for this package in AndroidManifest.xml (launcher icon entries).
     *
     * Only accept components with `targetActivity != null`: the **real** MainActivity name also starts with
     * `$packageName.MainActivity`, but it is not an alias (targetActivity is null),
     * and disabling it would invalidate every alias — it must be excluded.
     */
    @Suppress("DEPRECATION")
    private fun declaredLauncherAliases(): List<String> {
        return try {
            val info = packageManager.getPackageInfo(packageName, PackageManager.GET_ACTIVITIES)
            info.activities
                ?.filter {
                    it.name.startsWith("$packageName.MainActivity") && it.targetActivity != null
                }
                ?.map { it.name }
                ?: emptyList()
        } catch (e: Exception) {
            emptyList()
        }
    }


    private fun isUsageStatsPermissionGranted(): Boolean {
        return try {
            val appOps = getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                appOps.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), packageName)
            } else {
                appOps.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), packageName)
            }
            mode == AppOpsManager.MODE_ALLOWED
        } catch (e: Exception) {
            false
        }
    }

    /**
     * “Wait for process exit with a timeout”, compatible with older Android versions.
     *
     * Process.waitFor(long, TimeUnit) was added in API 26 (Android 8.0);
     * calling it on API 25 and below (see Android 7.1.2 in crash reports #87-#90) throws
     * NoSuchMethodError — it is an Error, not an Exception, so the existing catch(Exception) cannot stop it
     * and it takes down the thread-pool thread directly.
     *
     * Here we use the no-argument waitFor() (available since API 1) + a daemon thread join(timeout) to achieve equivalent semantics:
     * returns true if the process exits within timeoutMs, false on timeout (the caller destroys the process and degrades).
     */
    private fun waitForProcessCompat(process: java.lang.Process, timeoutMs: Long): Boolean {
        val waiter = Thread {
            try {
                process.waitFor()
            } catch (_: Throwable) {
                // waitFor() normally does not throw; swallow it so exceptions do not reach the uncaught handler
            }
        }
        waiter.isDaemon = true
        waiter.start()
        waiter.join(timeoutMs)
        return !waiter.isAlive
    }

    private fun checkRootAvailable(): Boolean {
        return try {
            val process = Runtime.getRuntime().exec(arrayOf("su", "-c", "id"))
            // Add a timeout to prevent su on customized ROMs such as vivo from hanging forever on a permission dialog,
            // which would make checkStatus / loadDirectory never return.
            val completed = waitForProcessCompat(process, 3 * 1000L)
            if (!completed) {
                process.destroy()
                return false
            }
            // An exit code of 0 alone is not enough (some vendor ROMs ship a non-standard su that may return 0
            // without real root). Verify that stdout contains uid=0 to ensure genuine root elevation,
            // avoiding a sticky useRootMode misjudgement that makes Android/data always fail through su and appear empty.
            val output = process.inputStream.bufferedReader().use { it.readText() }
            val exitCode = process.exitValue()
            exitCode == 0 && output.contains("uid=0")
        } catch (e: Exception) {
            false
        }
    }

    // Candidate su invocation forms (the index is the remembered “last successful” value, avoiding retrying from scratch each time).
    // ① Standard form, supported by Magisk / KernelSU / APatch;
    // ② -M = --mount-master, switching to the global mount namespace: on some ROMs, the app's own
    //    mount namespace cannot see /data/media/0 (the real FUSE backend); only through it can
    //    restricted directories such as Android/data be listed; otherwise find errors and output is empty;
    // ③ Legacy AOSP su syntax (su 0 sh -c ...).
    private val suVariants = arrayOf(
        arrayOf("su", "-c"),
        arrayOf("su", "-M", "-c"),
        arrayOf("su", "0", "sh", "-c"),
    )
    @Volatile private var preferredSuVariant = 0

    /// Execute a shell command.
    ///
    /// When [fallbackSu] is true (only for commands such as “list directory” where **empty output cannot distinguish “a truly empty directory”
    /// from “the command or path is unreachable”**), the root side tries multiple su invocation forms in order,
    /// The first form that produces output is adopted and remembered, and later calls reuse it preferentially.
    private fun runShellCommand(command: String, useRoot: Boolean, fallbackSu: Boolean = false): String {
        if (useRoot && fallbackSu) {
            val n = suVariants.size
            val order = (0 until n).sortedBy { (it - preferredSuVariant + n) % n }
            var last = ""
            for (idx in order) {
                val text = try {
                    readProcess(Runtime.getRuntime().exec(suVariants[idx] + command))
                } catch (e: Exception) {
                    "EXCEPTION: ${e.message}"
                }
                if (text.isNotBlank() && !text.startsWith("EXCEPTION:")) {
                    preferredSuVariant = idx
                    return text
                }
                last = text
            }
            return last
        }

        if (useRoot) {
            return readProcess(Runtime.getRuntime().exec(arrayOf("su", "-c", command)))
        }

        // Shizuku: execute as shell (uid 2000), inheriting the adbd environment (PATH works normally).
        val method = Shizuku::class.java.getDeclaredMethod("newProcess", Array<String>::class.java, Array<String>::class.java, String::class.java)
        method.isAccessible = true
        return readProcess(method.invoke(null, arrayOf("sh", "-c", command), null, null) as java.lang.Process)
    }

    /// Start a process and fully read stdout / stderr without losing either stream.
    ///
    /// ⚠️ Both streams **must** be drained concurrently. With the old “read stdout to EOF, then read stderr” approach,
    /// once the child writes more than the pipe buffer (~64 KB) to stderr it blocks on write, so stdout never reaches EOF either,
    /// and the two sides wait on each other in a deadlock — manifesting as loadDirectory never returning (the UI spins forever).
    /// The `2>/dev/null` at the end of commands previously only **masked** this hazard.
    private fun readProcess(process: java.lang.Process): String {
        val errBuf = StringBuilder()
        val errThread = Thread {
            try {
                BufferedReader(InputStreamReader(process.errorStream)).use { r ->
                    var l: String?
                    while (r.readLine().also { l = it } != null) errBuf.append(l).append("\n")
                }
            } catch (_: Exception) {
            }
        }
        errThread.isDaemon = true
        errThread.start()

        val outBuf = StringBuilder()
        BufferedReader(InputStreamReader(process.inputStream)).use { r ->
            var l: String?
            while (r.readLine().also { l = it } != null) outBuf.append(l).append("\n")
        }

        val exitCode = process.waitFor()
        errThread.join(500)

        val output = outBuf.toString()
        val errOutput = errBuf.toString()
        if (exitCode != 0 && output.isEmpty() && errOutput.isNotEmpty()) {
            throw Exception(errOutput.trim())
        }
        // On a non-zero exit code, append stderr to the end of the output (marked [stderr]) so the Dart side
        // can diagnose the failure cause (EACCES / cross-device / Read-only, etc.); return unchanged on success.
        if (exitCode != 0 && errOutput.isNotEmpty()) {
            return output + "[stderr] " + errOutput.trim()
        }
        return output
    }

    /// Resolve the real file path from an external-storage document URI.
    ///
    /// Handles only `com.android.externalstorage.documents` (the standard authority used by the system file picker / other file
    /// managers when sharing external-storage files): a document id looks like
    /// `primary:Download/foo.txt` ⇒ `/storage/emulated/0/Download/foo.txt`.
    /// Tree URIs (ACTION_OPEN_DOCUMENT_TREE) and other authorities always return null,
    /// falling back to the MediaStore DATA column / cache copy. Any parsing exception is swallowed and returns null.
    private fun resolveExternalStorageDocument(uri: Uri): String? {
        try {
            if (uri.authority != "com.android.externalstorage.documents") return null
            val docId = try {
                DocumentsContract.getDocumentId(uri)
            } catch (_: IllegalArgumentException) {
                DocumentsContract.getTreeDocumentId(uri)
            }
            val split = docId.split(":")
            if (split.size != 2) return null
            if (split[0] != "primary") return null
            val root = Environment.getExternalStorageDirectory().absolutePath
            val rel = split[1]
            return if (rel.isEmpty()) root else "$root/$rel"
        } catch (_: Exception) {
            return null
        }
    }

    /// Copy the contents of a content URI into the app cache and return a temporary file.
    /// Reused by both the “private-provider share” and “open after sharing from a restricted directory” paths.
    /// Returns null when the input stream cannot be opened (the caller reports RESOLVE_ERROR).
    private fun copyContentUriToCache(uri: Uri, fileName: String): File? {
        val cacheDir = applicationContext.cacheDir
        val prefix = "incoming_" + System.currentTimeMillis() + "_"
        val ext = if (fileName.contains(".")) {
            "." + fileName.substringAfterLast(".")
        } else {
            ""
        }
        val tempFile = File.createTempFile(prefix, ext, cacheDir)
        val inputStream = applicationContext.contentResolver.openInputStream(uri)
            ?: return null
        inputStream.use { stream ->
            FileOutputStream(tempFile).use { outputStream ->
                stream.copyTo(outputStream)
            }
        }
        return tempFile
    }
}
