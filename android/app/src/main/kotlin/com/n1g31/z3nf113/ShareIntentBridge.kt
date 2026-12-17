package com.n1g31.z3nf113

import android.content.Intent
import android.net.Uri
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Share-intent bridge: receives files (URIs) that third-party apps share to
 * Z3nF113 via ACTION_SEND / ACTION_SEND_MULTIPLE / ACTION_VIEW and hands them
 * to Dart unchanged.
 *
 * 🔴 Why not the receive_sharing_intent plugin: that plugin copies content://
 * streams into the app cache on the native side and returns the cache path
 * to Dart — ordinary directory files are copied for no reason ("open
 * containing folder" then points at the cache, not the original location).
 * This bridge only forwards the **original URI**; whether (and when) to copy
 * is decided by Dart after the user chooses "Open" / "Open containing
 * folder" (plain directories use the original path; restricted directories
 * such as Android/data are copied on demand).
 *
 * 🔴 Must be a **process-level singleton (object)**, for the same reason as
 * [SystemFilePickerBridge]: MainActivity extends audio_service's
 * AudioServiceFragmentActivity and uses a cached engine, so the Activity
 * may be destroyed and recreated while the FlutterEngine / Dart isolate
 * stays alive — state and the channel must be shared across instances
 * (static). Dart cooperates by actively re-checking getShareIntent when
 * returning to the foreground (resumed).
 *
 * Lifecycle:
 *  · onCreate / onNewIntent → [onLaunchIntent]: parse the intent and
 *    **reset** pending state (a launch with no share URI clears the old
 *    value so a completed request is not mis-detected on a later check);
 *  · Dart queries [getShareIntent] (idempotent, does not consume) → shows
 *    the "Open / Open containing folder" dialog;
 *  · Dart calls [consume] (as soon as processing starts) → clears pending
 *    so a resumed re-check does not pop the dialog again.
 */
object ShareIntentBridge {

    @Volatile
    private var channel: MethodChannel? = null

    /** Pending share URIs (original content:// or file://, never copied). */
    @Volatile
    private var pendingUris: List<String> = emptyList()

    /** MIME type declared by the sharing app (may be null). */
    @Volatile
    private var pendingMime: String? = null

    /**
     * Parse the launch intent. Called by MainActivity from onCreate
     * (notifyDart=false — the channel is usually not registered yet; Dart
     * will re-query after permissions are ready) and from onNewIntent
     * (notifyDart=true — actively push when the app is reused from the
     * background).
     */
    fun onLaunchIntent(intent: Intent?, notifyDart: Boolean) {
        val uris = mutableListOf<String>()
        var mime: String? = intent?.type
        when (intent?.action) {
            Intent.ACTION_SEND -> {
                val stream = getStreamExtra(intent)
                if (stream != null) uris.add(stream.toString())
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val streams = if (Build.VERSION.SDK_INT >= 33) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                }
                streams?.forEach { s -> uris.add(s.toString()) }
            }
            Intent.ACTION_VIEW -> {
                intent.data?.let { uris.add(it.toString()) }
                if (mime == null) mime = intent.type
            }
            else -> {
                // Ordinary launch: clear any residual from a previous round
                // so a Dart re-check does not mis-detect it.
                pendingUris = emptyList()
                pendingMime = null
                return
            }
        }
        if (uris.isEmpty()) {
            pendingUris = emptyList()
            pendingMime = null
            return
        }
        pendingUris = uris
        pendingMime = mime
        if (notifyDart) pushToDart()
    }

    private fun getStreamExtra(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }

    private fun pushToDart() {
        val uris = pendingUris
        if (uris.isEmpty()) return
        channel?.invokeMethod(
            "onShareIntent",
            mapOf("uris" to uris, "mime" to pendingMime)
        )
    }

    /** Register the Dart-side channel. */
    fun registerChannel(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL)
        channel?.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "getShareIntent" -> {
                    val uris = pendingUris
                    result.success(
                        if (uris.isEmpty()) {
                            null
                        } else {
                            mapOf("uris" to uris, "mime" to pendingMime)
                        }
                    )
                }
                "consume" -> {
                    pendingUris = emptyList()
                    pendingMime = null
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private const val CHANNEL = "com.n1g31.z3nf113/share_intent"
}
