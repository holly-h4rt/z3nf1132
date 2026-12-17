package com.n1g31.z3nf113

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.File

/**
 * Utility for loading custom icon images.
 *
 * Both pinned shortcuts and the 1×1 home-screen widget need user-imported
 * images turned into a square, down-sampled bitmap:
 * - Square: the icon container is square; non-square images must be center-
 *   cropped, otherwise they stretch and distort.
 * - Down-sampled: avoid stuffing multi-megapixel originals into RemoteViews /
 *   Icon, which would trigger TransactionTooLargeException on the binder.
 */
object IconImageLoader {

    fun loadSquare(file: File, size: Int): Bitmap? {
        return try {
            if (!file.exists()) return null

            // First pass: read dimensions only to compute sample size
            // (no pixel decode, memory-safe).
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.absolutePath, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

            var sampleSize = 1
            while (bounds.outWidth / (sampleSize * 2) >= size &&
                bounds.outHeight / (sampleSize * 2) >= size
            ) {
                sampleSize *= 2
            }

            val decodeOptions = BitmapFactory.Options().apply { inSampleSize = sampleSize }
            val decoded = BitmapFactory.decodeFile(file.absolutePath, decodeOptions) ?: return null

            // Center-crop to square.
            val side = minOf(decoded.width, decoded.height)
            val square = if (decoded.width == decoded.height) {
                decoded
            } else {
                Bitmap.createBitmap(
                    decoded,
                    (decoded.width - side) / 2,
                    (decoded.height - side) / 2,
                    side,
                    side
                ).also { if (it !== decoded) decoded.recycle() }
            }

            if (square.width == size && square.height == size) {
                square
            } else {
                Bitmap.createScaledBitmap(square, size, size, true).also {
                    if (it !== square) square.recycle()
                }
            }
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }
}
