package com.n1g31.z3nf113

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.widget.Toast
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * System file selector bridging: When letting third-party apps (QQ/WeChat, etc.) use ACTION_GET_CONTENT to select files,
 * Use Z3nF113's own file browser directly instead of the one rendered by DocumentsUI in the system selector
 * Simple "Z3nF113 Storage" list page.
 *
 * process:
 * 1. Third-party App launches ACTION_GET_CONTENT → Z3nF113 appears in the system chooser → Start MainActivity;
 * 2. Activity.onCreate called [onLaunchIntent] before. Note that this time it is started by "Select File";
 * 3. The Dart side queries getPickerInfo and then opens InternalFilePickerScreen for the user to select;
 * 4. Dart adjusts finishPick(paths) → Convert the path here to Z3nF113DocumentsProvider
 * document URI is returned to the caller and ends this page.
 *
 * 🔴 Must be a **process-level singleton (object)** and cannot hold state by Activity instance like earlier versions.
 * Reason: MainActivity inherits AudioServiceFragmentActivity of audio_service, which uses
 * **Cache Engine** (getCachedEngineId() = "audio_service_engine", shouldDestroyEngineWithHost()
 * return false). Therefore, when "Z3nF113 is not closed in the background", the system will destroy the Activity, but the process, FlutterEngine
 * With Dart isolate all survive:
 * - Flutter will **skip the Dart entry** for cached engines (doInitialFlutterViewRun returns directly),
 * ⇒ Dart **will not** re-execute main() / initState, and only checks the picker status once in initState
 * The writing method will always stop at the last result. This is the root cause of "cold start can enter the selector, but background reuse cannot."
 * - The new MainActivity instance will go through onCreate / configureFlutterEngine again, and the state it writes must
 * Can be read immediately by Dart; the one registering the channel may be an old instance, and the one reading the status may be a new instance.
 * So the state and channel must be shared (static).
 * Dart side cooperation: actively check getPickerInfo when returning to the front desk (AppLifecycleState.resumed).
 */
object SystemFilePickerBridge {

    /** The currently active Activity instance (used by setResult/finish). Updated with each instance's onCreate. */
    @Volatile
    private var activity: Activity? = null

    @Volatile
    private var channel: MethodChannel? = null

    /** Is this time called by a third-party app for the purpose of "selecting files"? */
    @Volatile
    var isPickerLaunch = false
        private set

    /** Whether the caller allows multiple selections (Intent.EXTRA_ALLOW_MULTIPLE). */
    @Volatile
    var allowMultiple = false
        private set

    /** The MIME type requested by the caller (may be a wildcard type or null, i.e. no restriction). */
    @Volatile
    var mimeType: String? = null
        private set

    /** Register the current Activity instance and ensure that setResult / finish hits the latest one. */
    fun attach(activity: Activity) {
        this.activity = activity
    }

    /** Actively push the picker request to the Dart side; Dart silently ignores it when the processor is not registered. */
    private fun pushToDart() {
        val ch = channel
        ch?.invokeMethod(
            "onPickerIntent",
            mapOf(
                "isPicker" to true,
                "allowMultiple" to allowMultiple,
                "mime" to mimeType
            )
        )
    }

    /**
     * Read the intent and determine whether it is the system file selector mode.
     *
     * When [notifyDart] is true, if the processor has been registered on the Dart side, the picker will be
     * Request push to it. Used for `onNewIntent`: MainActivity is singleTask and Z3nF113 is already in the background
     * Third-party calls will not run onCreate. Only active push can allow Dart to switch to the file selection interface.
     * ⚠️ Push is just a "faster step" optimization, **not** the only way - when the Activity is rebuilt after being destroyed by the system
     * OnNewIntent will not be called back, and can only be checked when Dart returns to the foreground (see the file header description).
     */
    fun onLaunchIntent(activity: Activity, intent: Intent?, notifyDart: Boolean = false) {
        attach(activity)
        val action = intent?.action
        val isPicker = action == Intent.ACTION_GET_CONTENT ||
            action == Intent.ACTION_PICK ||
            action == Intent.ACTION_OPEN_DOCUMENT
        if (!isPicker) {
            // 🔴 This else branch cannot be omitted: under the cache engine, Dart isolate will survive multiple starts.
            // If the selector status of the previous round is not reset, the next normal startup (click the desktop icon/notification) will be
            // Dart's supplementary check misjudged "it's time to select files again", and the interface was stuck on the selector host page.
            resetLaunchState()
            return
        }
        isPickerLaunch = true
        allowMultiple = intent?.getBooleanExtra(Intent.EXTRA_ALLOW_MULTIPLE, false) ?: false
        mimeType = intent?.type
        if (notifyDart) pushToDart()
    }

    /**
     * Reset after the file selection process is completed to prevent the "completed request" from being misjudged as still in progress by the next supplementary check.
     * (Dart will check getPickerInfo when it returns to the front desk).
     */
    private fun resetLaunchState() {
        isPickerLaunch = false
        allowMultiple = false
        mimeType = null
    }

    /** Register a channel for calls from the Dart side. */
    fun registerChannel(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL)
        channel?.setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "getPickerInfo" -> {
                    result.success(
                        mapOf(
                            "isPicker" to isPickerLaunch,
                            "allowMultiple" to allowMultiple,
                            "mime" to mimeType
                        )
                    )
                }
                "finishPick" -> {
                    val paths = call.argument<List<String>>("paths") ?: emptyList()
                    result.success(deliverPickedFiles(paths))
                }
                "cancelPick" -> {
                    activity?.setResult(Activity.RESULT_CANCELED)
                    resetLaunchState()
                    activity?.finish()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * Convert the file path selected on the Dart side into document URI of Z3nF113DocumentsProvider and pass it back to the caller.
     * Only paths under /storage/emulated/0 are supported - consistent with the root exposed by the provider.
     * @return Whether the return is successful; false means there is no available URI (processed by "Cancel").
     */
    private fun deliverPickedFiles(paths: List<String>): Boolean {
        val act = activity ?: return false
        val limited = if (allowMultiple) paths else paths.take(1)
        val uris = limited.mapNotNull { path -> buildDocumentUriForPath(act, path) }
        if (uris.isEmpty()) {
            // The selected file is not under the internal storage root exposed by the provider, and readable URI cannot be returned.
            Toast.makeText(act, R.string.picker_only_internal_storage, Toast.LENGTH_LONG).show()
            act.setResult(Activity.RESULT_CANCELED)
            resetLaunchState()
            act.finish()
            return false
        }
        val data = Intent()
        if (uris.size == 1) {
            data.data = uris[0]
        } else {
            // Multiple selection: ClipData carries all URI, while keeping data pointing to the first one
            // (Compatible with older callers of read-only Intent.data).
            val clip = ClipData.newUri(act.contentResolver, "Z3nF113", uris[0])
            for (i in 1 until uris.size) {
                clip.addItem(ClipData.Item(uris[i]))
            }
            data.clipData = clip
            data.data = uris[0]
        }
        // The caller of OPEN_DOCUMENT will usually takePersistableUriPermission() hold this URI for a long time
        // (For example, recording the selected file into your own database), without the PERSISTABLE mark, the call will fail.
        // GET_CONTENT There is no harm in bringing it to the scene.
        data.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        data.addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        act.setResult(Activity.RESULT_OK, data)
        resetLaunchState()
        act.finish()
        return true
    }

    /**
     * File path → document URI of Z3nF113DocumentsProvider.
     * The docId rules are strictly consistent with Z3nF113DocumentsProvider.getDocIdForFile() (rootId = "primary").
     */
    private fun buildDocumentUriForPath(act: Activity, path: String): Uri? {
        val abs = File(path).absolutePath
        if (!abs.startsWith(ROOT)) return null
        var rel = abs.substring(ROOT.length)
        if (rel.startsWith("/")) rel = rel.substring(1)
        if (rel.isEmpty()) return null
        val authority = "${act.packageName}$DOCUMENTS_AUTHORITY_SUFFIX"
        return DocumentsContract.buildDocumentUri(authority, "primary:$rel")
    }

    private const val CHANNEL = "com.n1g31.z3nf113/file_picker"
    private const val ROOT = "/storage/emulated/0"
    // Consistent with android:authorities="${applicationId}.documents" of provider in AndroidManifest
    private const val DOCUMENTS_AUTHORITY_SUFFIX = ".documents"
}
