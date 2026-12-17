package com.n1g31.z3nf113

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.FileObserver
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * In-place encrypted directory real-time monitoring of front-end services - Z3nF113 local patch (2026-10-02).
 *
 * Background: In-place encryption is a one-time action. After that, external apps such as cameras write new files into the encrypted directory.
 * It will always be plain text (see WORKLOG 2026-10-02 "Encrypted New Files" entry). For this service
 * FileObserver (inotify) monitors the registered in-place encryption directory and pushes new file events back to Dart.
 * From the Dart side [quiet period → determine plaintext → in-place encryption], "automatic encryption of new files" is implemented.
 *
 * Channel protocol (MethodChannel `com.n1g31.z3nf113/crypt_watch`):
 * - Dart → native: `start(paths, pendingPaths, title, contentText)` / `stop()`
 * - Native → Dart: `onFileChanged {dir, name, event}`
 *
 * ⚠️ FileObserver is **non-recursive** (only monitors a single directory), so build one for each registered directory
 * observer; writes in subdirectories are not monitored for the time being (the camera directory is flat and covers the main scene).
 * The event callback thread is the working thread of FileObserver and must be posted to the main thread to call the channel
 * and modify the observer table.
 *
 * ## pending monitoring (2026-10-02 user reported failure)
 * In-place encryption of directory name encryption (standard) will replace `/DCIM/Camera` with the ciphertext directory name ⇒ Camera
 * The original directory cannot be detected ⇒ **Rebuild the plaintext directory with the same name** and continue writing photos. This directory is often used when the service starts
 * If it doesn't exist yet, Dart will put it into `pendingPaths`: here first monitor its **parent directory**, once
 * CREATE/MOVED_TO When a subdirectory with the same name appears, it will be "converted" to monitor directly and notify Dart - otherwise
 * New photos will not be incorporated until the next time the app is opened and scanned (the text will always be exposed).
 */
class CryptWatchForegroundService : Service() {

    companion object {
        private const val TAG = "CryptWatchService"
        private const val CHANNEL_ID = "crypt_watch_channel"
        private const val NOTIFICATION_ID = 1004

        /** Monitored event mask: write completion/move in/new/delete (deletion is only used to maintain the observer table) */
        private const val WATCH_MASK = FileObserver.CREATE or
                FileObserver.CLOSE_WRITE or
                FileObserver.MOVED_TO or
                FileObserver.DELETE or
                FileObserver.DELETE_SELF or
                FileObserver.MOVE_SELF

        /** The event callback channel registered on the Dart side (assigned by MainActivity after the engine is ready) */
        @Volatile
        var eventChannel: MethodChannel? = null

        private val mainHandler = Handler(Looper.getMainLooper())

        @Volatile
        private var isRunning = false
    }

    /** Directory that is being listened to directly (main thread only reads and writes) */
    private val observers = HashMap<String, FileObserver>()

    /** pending parent directory monitoring table: parentPath -> observer (only the main thread changes) */
    private val pendingParentWatchers = HashMap<String, FileObserver>()

    /** Pending subpath that does not yet exist: parentPath -> (childName -> childPath).
     * onEvent reads in the worker thread and writes in the main thread ⇒ Use a concurrent container. */
    private val pendingByParent =
        ConcurrentHashMap<String, ConcurrentHashMap<String, String>>()

    /** The direct monitoring directory converted from pending: it must be re-hung back to pending after deleting_self */
    private val promotedPending: MutableSet<String> =
        ConcurrentHashMap.newKeySet()

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.getStringExtra("action") ?: "start"
        if (action == "stop") {
            stopWatchers()
            isRunning = false
            try { stopForeground(STOP_FOREGROUND_REMOVE) } catch (_: Exception) {}
            stopSelf()
            return START_NOT_STICKY
        }

        val title = intent?.getStringExtra("title") ?: "Z3nF113 automatic encryption"
        val contentText = intent?.getStringExtra("contentText") ?: "Protecting encrypted directory"
        startForeground(NOTIFICATION_ID, buildNotification(title, contentText))

        @Suppress("UNCHECKED_CAST")
        val paths = intent?.getStringArrayExtra("paths")?.toList() ?: emptyList()
        val pendingPaths =
            intent?.getStringArrayExtra("pendingPaths")?.toList() ?: emptyList()
        applyPaths(paths, pendingPaths)
        isRunning = true
        // Issue #92: When the dataSync front-end service’s 6-hour quota expires and is asked to stop by the system,
        // Rebuilding an empty listening service with no paths is pointless and will trigger the timeout again.
        return START_NOT_STICKY
    }

    /**
     * API 35+ system callbacks: dataSync background expires in 6 hours. First notify Dart to shut down
     * Automatic encryption switch, then stop monitoring, pick up notifications, and stopSelf to avoid hard killing of processes by the system.
     */
    override fun onTimeout(startId: Int, reason: Int) {
        Log.w(TAG, "dataSync foreground timeout reason=$reason, stopping crypt watch")
        try {
            eventChannel?.invokeMethod("onServiceTimeout", mapOf("reason" to reason))
        } catch (_: Exception) {
        }
        stopWatchers()
        isRunning = false
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        stopSelf(startId)
    }

    /** Rebuild all observers using the directory table passed in by Flutter */
    private fun applyPaths(paths: List<String>, pendingPaths: List<String>) {
        stopWatchers()
        pendingByParent.clear()
        promotedPending.clear()
        for (path in paths) {
            watchDir(path)
        }
        for (path in pendingPaths) {
            val f = File(path)
            when {
                f.isDirectory -> {
                    // The service has been rebuilt while it is running: direct listening
                    promotedPending.add(path)
                    watchDir(path)
                }
                f.exists() -> Log.w(TAG, "pending path exists but not a dir: $path")
                else -> registerPending(path)
            }
        }
        Log.i(
            TAG,
            "watching ${observers.size} directories, " +
                    "${pendingByParent.values.sumOf { it.size }} pending"
        )
    }

    /** Create direct monitoring for a single existing directory (the observer table is only changed by the main thread) */
    private fun watchDir(path: String) {
        val observer = object : FileObserver(path, WATCH_MASK) {
            override fun onEvent(event: Int, relativePath: String?) {
                if (relativePath == null) return
                // ⚠️ inotify original mask will OR the flag bit (directory event must carry IN_ISDIR
                // 0x40000000): `event == FileObserver.CREATE` This type of ** exact equivalent
                // Compare** all mismatches for directory-level events ⇒ The directory with the same name reconstructed by mkdir will always match
                // Not listed ⇒ pending and will never become a regular employee (2026-10-03 user test). Cover it up first
                // Only the event type is left in the flag bit, and then compared.
                val type = event and FileObserver.ALL_EVENTS
                val eventName = when (type) {
                    FileObserver.CLOSE_WRITE -> "close_write"
                    FileObserver.MOVED_TO -> "moved_to"
                    FileObserver.CREATE -> "create"
                    FileObserver.DELETE -> "delete"
                    FileObserver.DELETE_SELF -> "delete_self"
                    FileObserver.MOVE_SELF -> "move_self"
                    else -> return
                }
                if (type == FileObserver.DELETE_SELF || type == FileObserver.MOVE_SELF) {
                    // The monitored directory itself is gone (maybe it was deleted after Dart merge completed the merge)
                    // Plain text sibling directory): Stop the observer; pending ones must be re-established
                    // Hang back the pending monitoring and wait for the camera to be rebuilt next time.
                    mainHandler.post {
                        observers.remove(path)?.let {
                            try {
                                it.stopWatching()
                            } catch (_: Exception) {
                            }
                        }
                        if (promotedPending.remove(path)) {
                            // Before re-hanging pending, check whether the directory has been rebuilt by the camera: merge
                            // There is a race condition between delete and camera mkdir - camera may be in DELETE_SELF
                            // The directory with the same name was rebuilt earlier (the new photos are already in it). At this time the directory has
                            // Exists, the pending CREATE will never come, and must be directly monitored.
                            // (CLOSE_WRITE of subsequent file events will trigger the Dart side merge).
                            val f = File(path)
                            if (f.isDirectory) {
                                promotedPending.add(path)
                                watchDir(path)
                                deliverEvent(path, f.name, "create")
                            } else {
                                registerPending(path)
                            }
                        }
                    }
                    return
                }
                deliverEvent(path, relativePath, eventName)
            }
        }
        try {
            observer.startWatching()
            observers[path] = observer
        } catch (e: Exception) {
            Log.e(TAG, "startWatching failed: $path", e)
        }
    }

    /** Register a directory that does not yet exist: monitor its parent directory and convert it to a regular directory if a subdirectory with the same name appears. */
    private fun registerPending(path: String) {
        val f = File(path)
        val parent = f.parent ?: return
        pendingByParent
            .getOrPut(parent) { ConcurrentHashMap() }[f.name] = path
        armParentWatcher(parent)
    }

    /** Hang CREATE/MOVED_TO monitoring on the parent directory of pending (if there is already a direct monitoring, it will not be hung up again) */
    private fun armParentWatcher(parent: String) {
        if (observers.containsKey(parent)) return
        if (pendingParentWatchers.containsKey(parent)) return
        val mask = FileObserver.CREATE or FileObserver.MOVED_TO
        val observer = object : FileObserver(parent, mask) {
            override fun onEvent(event: Int, relativePath: String?) {
                if (relativePath == null) return
                val child = pendingByParent[parent]?.get(relativePath) ?: return
                // mkdir triggered CREATE with IN_ISDIR flag ⇒ Exact equivalence comparison mismatch
                // ⇒ Positive rotation is never triggered; first mask the flag and then compare (same as watchDir).
                val type = event and FileObserver.ALL_EVENTS
                if (type != FileObserver.CREATE && type != FileObserver.MOVED_TO) return
                mainHandler.post {
                    val map = pendingByParent[parent] ?: return@post
                    if (map.remove(relativePath) == null) return@post
                    if (map.isEmpty()) pendingByParent.remove(parent)
                    // The monitoring of the parent directory completes its mission: subsequent events are handled by the subdirectory's own observer
                    pendingParentWatchers.remove(parent)?.let {
                        try {
                            it.stopWatching()
                        } catch (_: Exception) {
                        }
                    }
                    val childPath = File(parent, relativePath).absolutePath
                    if (File(childPath).isDirectory) {
                        promotedPending.add(childPath)
                        watchDir(childPath)
                        deliverEvent(childPath, relativePath, "create")
                    }
                }
            }
        }
        try {
            observer.startWatching()
            pendingParentWatchers[parent] = observer
        } catch (e: Exception) {
            Log.e(TAG, "parent startWatching failed: $parent", e)
        }
    }

    /** Deliver the file event back to Dart (main thread; silently discard the channel when it is not ready, and make up for it by scanning) */
    private fun deliverEvent(watchedDir: String, relativePath: String, event: String) {
        mainHandler.post {
            val channel = eventChannel ?: return@post
            val args = mapOf(
                "dir" to watchedDir,
                "name" to relativePath,
                "event" to event,
            )
            channel.invokeMethod("onFileChanged", args)
        }
    }

    private fun stopWatchers() {
        for ((path, observer) in observers) {
            try {
                observer.stopWatching()
            } catch (e: Exception) {
                Log.e(TAG, "stopWatching failed: $path", e)
            }
        }
        observers.clear()
        for ((parent, observer) in pendingParentWatchers) {
            try {
                observer.stopWatching()
            } catch (e: Exception) {
                Log.e(TAG, "stop parent watching failed: $parent", e)
            }
        }
        pendingParentWatchers.clear()
    }

    private fun buildNotification(title: String, contentText: String): Notification {
        val notificationIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            this, 0, notificationIntent,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            else
                PendingIntent.FLAG_UPDATE_CURRENT
        )
        val iconResId = resources.getIdentifier("ic_launcher", "mipmap", packageName).let {
            if (it != 0) it else android.R.drawable.ic_dialog_info
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(title)
            .setContentText(contentText)
            .setSmallIcon(iconResId)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val name = "Z3nF113 automatic encryption"
            val importance = NotificationManager.IMPORTANCE_LOW
            val channel = NotificationChannel(CHANNEL_ID, name, importance).apply {
                description = "Z3nF113 encrypted directory watch service"
                setShowBadge(false)
            }
            val notificationManager =
                getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.createNotificationChannel(channel)
        }
    }

    override fun onDestroy() {
        stopWatchers()
        isRunning = false
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }
}
