package com.n1g31.z3nf113

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.max

/**
 * "Safe decode" bridge for HEIC/HEIF (issue #61).
 *
 * Background: on Android the Flutter engine hands formats that Skia does not
 * understand (camera HEIC/HEIF) to `AndroidImageGenerator`, which uses Java
 * `ImageDecoder` to decode the **full-resolution** image and ignores any
 * cacheWidth / ResizeImage passed from Dart. If Java throws (OOM, 10-bit HDR,
 * corrupt data), the engine's
 * `android_image_generator.cc(117) FML_CHECK(fml::jni::CheckException(env))`
 * aborts with SIGABRT — Dart-side try/catch, errorBuilder and ResizeImage
 * cannot catch it.
 *
 * This bridge bypasses that path: it decodes on a **single thread** with
 * `ImageDecoder` at a reduced sample size, swallows every Throwable
 * (including OutOfMemoryError), and returns ordinary JPEG bytes that Skia
 * can decode without ever touching ImageGenerator again.
 *
 * Key points:
 *  1. `ALLOCATOR_SOFTWARE` — avoids HARDWARE bitmaps and allows
 *     setTargetSampleSize;
 *  2. `MEMORY_POLICY_LOW_RAM` — lowers the peak heap during decode;
 *  3. Single-thread executor — concurrent full-size HEIC decodes of dozens
 *     of list items are the main OOM source;
 *  4. Catch-all `Throwable` — failure only returns null (Dart shows a format
 *     icon); never abort.
 */
object HeifDecoderBridge {
    private const val CHANNEL = "com.n1g31.z3nf113/heif_decoder"
    private const val MAX_SOURCE_BYTES = 120L * 1024 * 1024

    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "z3nf113-heif").apply { isDaemon = true }
    }

    fun registerChannel(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method != "decode") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")
            val side = call.argument<Int>("side") ?: 2048
            if (path.isNullOrEmpty()) {
                result.success(null)
                return@setMethodCallHandler
            }
            worker.execute {
                // decodeToJpeg already catches exceptions; an outer catch
                // still guarantees that result is always replied to.
                val reply = try {
                    decodeToJpeg(path, side.coerceIn(64, 4096))
                } catch (_: Throwable) {
                    null
                }
                mainHandler.post { result.success(reply) }
            }
        }
    }

    /**
     * Returns `[bytes, width, height]`: bytes is the down-sampled JPEG;
     * width/height are the **original** dimensions (used by "fit height"
     * display mode so scaling is independent of the down-sample).
     * Any failure returns null.
     */
    @SuppressLint("NewApi")
    private fun decodeToJpeg(path: String, targetSide: Int): Map<String, Any>? {
        // ImageDecoder needs API 28; lower versions never produce HEIC photos.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null
        val file = File(path)
        if (!file.isFile || file.length() > MAX_SOURCE_BYTES) return null

        var decoded: Bitmap? = null
        var converted: Bitmap? = null
        return try {
            var sourceWidth = 0
            var sourceHeight = 0
            decoded = ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
                sourceWidth = info.size.width
                sourceHeight = info.size.height
                val longest = max(sourceWidth, sourceHeight)
                // sample must be a power of two; constrain the long edge of
                // the target bitmap to targetSide so peak memory ≈
                // targetSide² × 4 B, independent of original pixel count.
                var sample = 1
                while (longest / sample > targetSide && sample < 64) sample *= 2
                if (sample > 1) decoder.setTargetSampleSize(sample)
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.memorySizePolicy = ImageDecoder.MEMORY_POLICY_LOW_RAM
            }
            val src = decoded ?: return null

            // 10-bit HDR HEIF may produce RGBA_F16 / HARDWARE bitmaps that
            // cannot be compressed to JPEG directly; flatten to ARGB_8888
            // (white background when alpha is present). Size is already
            // down-sampled, so this extra allocation is at most a few tens
            // of MB and is safe.
            val target = if (src.config == Bitmap.Config.ARGB_8888 && !src.hasAlpha()) {
                src
            } else {
                val flat = Bitmap.createBitmap(src.width, src.height, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(flat)
                canvas.drawColor(Color.WHITE)
                canvas.drawBitmap(src, 0f, 0f, null)
                converted = flat
                flat
            }

            val out = ByteArrayOutputStream()
            if (!target.compress(Bitmap.CompressFormat.JPEG, 88, out)) return null
            mapOf(
                "bytes" to out.toByteArray(),
                "width" to sourceWidth,
                "height" to sourceHeight,
            )
        } catch (_: Throwable) {
            null
        } finally {
            try { converted?.recycle() } catch (_: Throwable) {}
            try { if (converted !== decoded) decoded?.recycle() } catch (_: Throwable) {}
        }
    }
}
