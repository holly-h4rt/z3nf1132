package com.n1g31.z3nf113

import android.content.res.AssetFileDescriptor
import android.database.Cursor
import android.database.MatrixCursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Point
import android.media.MediaMetadataRetriever
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsProvider
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.security.MessageDigest

class Z3nF113DocumentsProvider : DocumentsProvider() {

    private val DEFAULT_ROOT_PROJECTION = arrayOf(
        DocumentsContract.Root.COLUMN_ROOT_ID,
        DocumentsContract.Root.COLUMN_MIME_TYPES,
        DocumentsContract.Root.COLUMN_FLAGS,
        DocumentsContract.Root.COLUMN_ICON,
        DocumentsContract.Root.COLUMN_TITLE,
        DocumentsContract.Root.COLUMN_SUMMARY,
        DocumentsContract.Root.COLUMN_DOCUMENT_ID,
        DocumentsContract.Root.COLUMN_AVAILABLE_BYTES
    )

    private val DEFAULT_DOCUMENT_PROJECTION = arrayOf(
        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
        DocumentsContract.Document.COLUMN_MIME_TYPE,
        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
        DocumentsContract.Document.COLUMN_LAST_MODIFIED,
        DocumentsContract.Document.COLUMN_FLAGS,
        DocumentsContract.Document.COLUMN_SIZE
    )

    override fun onCreate(): Boolean {
        return true
    }

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val flags = DocumentsContract.Root.FLAG_LOCAL_ONLY or 
                    DocumentsContract.Root.FLAG_SUPPORTS_CREATE or 
                    DocumentsContract.Root.FLAG_SUPPORTS_IS_CHILD

        val result = MatrixCursor(projection ?: DEFAULT_ROOT_PROJECTION)
        val row = result.newRow()
        row.add(DocumentsContract.Root.COLUMN_ROOT_ID, "primary")
        row.add(DocumentsContract.Root.COLUMN_DOCUMENT_ID, getDocIdForFile(File("/storage/emulated/0")))
        row.add(DocumentsContract.Root.COLUMN_MIME_TYPES, "*/*")
        row.add(DocumentsContract.Root.COLUMN_FLAGS, flags)
        row.add(DocumentsContract.Root.COLUMN_TITLE, "Z3nF113 Storage")
        // The subtitle also serves as a guide: Click on the item body in the drawer to enter a list rendered by DocumentsUI.
        // Click "↪ (Open with application)" on the right to enter the Z3nF113 own selector, and use a prompt to reduce errors.
        row.add(
            DocumentsContract.Root.COLUMN_SUMMARY,
            context?.getString(R.string.picker_root_summary) ?: "Internal storage"
        )
        row.add(DocumentsContract.Root.COLUMN_ICON, android.R.drawable.sym_def_app_icon)
        
        try {
            val stat = android.os.StatFs("/storage/emulated/0")
            val availableBytes = stat.availableBlocksLong * stat.blockSizeLong
            row.add(DocumentsContract.Root.COLUMN_AVAILABLE_BYTES, availableBytes)
        } catch (e: Exception) {
            row.add(DocumentsContract.Root.COLUMN_AVAILABLE_BYTES, 0L)
        }

        return result
    }

    override fun queryDocument(documentId: String?, projection: Array<out String>?): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val file = getFileForDocId(documentId ?: "primary:")
        includeFile(result, documentId, file)
        return result
    }

    override fun queryChildDocuments(
        parentDocumentId: String?,
        projection: Array<out String>?,
        sortOrder: String?
    ): Cursor {
        val result = MatrixCursor(projection ?: DEFAULT_DOCUMENT_PROJECTION)
        val parent = getFileForDocId(parentDocumentId ?: "primary:")
        parent.listFiles()?.forEach { file ->
            val childId = getDocIdForFile(file)
            includeFile(result, childId, file)
        }
        return result
    }

    override fun openDocument(
        documentId: String?,
        mode: String?,
        signal: CancellationSignal?
    ): ParcelFileDescriptor {
        val file = getFileForDocId(documentId ?: "")
        val accessMode = ParcelFileDescriptor.parseMode(mode ?: "r")
        return ParcelFileDescriptor.open(file, accessMode)
    }

    // ===== Thumbnails: Let the "Open Documents" list rendered by DocumentsUI display image/video thumbnails =====
    // The approach is consistent with AOSP FileSystemProvider: decode → write provider private cache → return read-only fd.
    // Unsupported types will directly throw FileNotFoundException, and DocumentsUI will fall back to the general MIME icon.

    override fun openDocumentThumbnail(
        documentId: String,
        sizeHint: Point,
        signal: CancellationSignal?
    ): AssetFileDescriptor {
        val file = getFileForDocId(documentId)
        if (!file.isFile) throw FileNotFoundException("No thumbnail for $documentId")

        val mime = getMimeType(file)
        val bitmap = when {
            mime.startsWith("image/") -> decodeImageThumbnail(file, signal)
            mime.startsWith("video/") -> decodeVideoThumbnail(file, signal)
            else -> null
        } ?: throw FileNotFoundException("Thumbnail not available for $documentId")

        val out = thumbnailCacheFile(documentId)
        // Write the temporary file first and then rename it atomically: half-written files will not be read when concurrently requesting the same docId.
        val tmp = File(out.parentFile, ".tmp-" + out.name)
        try {
            FileOutputStream(tmp).use { fos -> bitmap.compress(Bitmap.CompressFormat.JPEG, 85, fos) }
            if (!tmp.renameTo(out)) {
                out.delete()
                if (!tmp.renameTo(out)) throw FileNotFoundException("Failed to write thumbnail")
            }
        } finally {
            tmp.delete()
            bitmap.recycle()
        }
        return AssetFileDescriptor(
            ParcelFileDescriptor.open(out, ParcelFileDescriptor.MODE_READ_ONLY),
            0,
            out.length()
        )
    }

    /** Image thumbnail: Calculate inSampleSize according to size and then decode the entire image to avoid large images OOM. */
    private fun decodeImageThumbnail(file: File, signal: CancellationSignal?): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        var sample = 1
        while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= THUMB_MAX_DIMENSION) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        signal?.throwIfCanceled()
        return BitmapFactory.decodeFile(file.absolutePath, opts)
    }

    /** Video thumbnail: get key frames. On failure, null is returned, and the caller falls back to the universal icon. */
    private fun decodeVideoThumbnail(file: File, signal: CancellationSignal?): Bitmap? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            signal?.throwIfCanceled()
            retriever.getFrameAtTime(
                0,
                MediaMetadataRetriever.OPTION_CLOSEST_SYNC
            )
        } catch (e: Exception) {
            null
        } finally {
            try {
                retriever.release()
            } catch (e: Exception) {
                // Failure of release does not affect the results
            }
        }
    }

    /**
     * Thumbnail cache file: cacheDir/saf_thumbs/<md5(documentId)>.jpg.
     * If the upper limit is exceeded, the entire directory can be cleared (thumbnails can be rebuilt at any time, and precise LRU is not required).
     */
    private fun thumbnailCacheFile(documentId: String): File {
        val dir = File(context!!.cacheDir, "saf_thumbs")
        if (!dir.exists()) dir.mkdirs()
        val existing = dir.listFiles()
        if (existing != null && existing.size > THUMB_CACHE_MAX_FILES) {
            existing.forEach { it.delete() }
        }
        val digest = MessageDigest.getInstance("MD5")
            .digest(documentId.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        return File(dir, "$digest.jpg")
    }

    private companion object {
        /** The longest side target of the thumbnail (px), which is of the same order as the commonly used request size of DocumentsUI. */
        const val THUMB_MAX_DIMENSION = 512

        /** The upper limit for the number of thumbnail cache files. If it exceeds the limit, the entire directory will be cleared. */
        const val THUMB_CACHE_MAX_FILES = 128
    }

    override fun createDocument(
        parentDocumentId: String?,
        mimeType: String?,
        displayName: String?
    ): String {
        val parent = getFileForDocId(parentDocumentId ?: "")
        val file = File(parent, displayName ?: "unnamed")
        try {
            if (DocumentsContract.Document.MIME_TYPE_DIR == mimeType) {
                file.mkdirs()
            } else {
                file.createNewFile()
            }
        } catch (e: Exception) {
            throw FileNotFoundException("Failed to create document: ${e.message}")
        }
        return getDocIdForFile(file)
    }

    override fun deleteDocument(documentId: String?) {
        val file = getFileForDocId(documentId ?: "")
        if (!file.deleteRecursively()) {
            throw FileNotFoundException("Failed to delete document: $documentId")
        }
    }

    override fun isChildDocument(parentDocumentId: String?, documentId: String?): Boolean {
        if (parentDocumentId == null || documentId == null) return false
        val parent = getFileForDocId(parentDocumentId)
        val child = getFileForDocId(documentId)
        return child.absolutePath.startsWith(parent.absolutePath)
    }

    // Helper functions to map DocumentId to File path and vice versa
    private fun getFileForDocId(documentId: String): File {
        val target = if (documentId.startsWith("primary:")) {
            val relPath = documentId.substring("primary:".length)
            File("/storage/emulated/0", relPath)
        } else {
            File("/storage/emulated/0")
        }
        return target
    }

    private fun getDocIdForFile(file: File): String {
        val rootPath = "/storage/emulated/0"
        val path = file.absolutePath
        return if (path.startsWith(rootPath)) {
            var relPath = path.substring(rootPath.length)
            if (relPath.startsWith("/")) {
                relPath = relPath.substring(1)
            }
            "primary:$relPath"
        } else {
            "primary:"
        }
    }

    private fun includeFile(result: MatrixCursor, docId: String?, file: File) {
        val flags = DocumentsContract.Document.FLAG_SUPPORTS_DELETE or
                    DocumentsContract.Document.FLAG_SUPPORTS_WRITE

        val mimeType = getMimeType(file)
        val finalFlags = if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
            flags or DocumentsContract.Document.FLAG_DIR_SUPPORTS_CREATE
        } else {
            // Tell DocumentsUI that this document can request thumbnails (openDocumentThumbnail),
            // Otherwise the image/video will only show the generic MIME icon in the system selector.
            flags or DocumentsContract.Document.FLAG_SUPPORTS_THUMBNAIL
        }

        val row = result.newRow()
        row.add(DocumentsContract.Document.COLUMN_DOCUMENT_ID, docId)
        row.add(DocumentsContract.Document.COLUMN_DISPLAY_NAME, file.name)
        row.add(DocumentsContract.Document.COLUMN_SIZE, file.length())
        row.add(DocumentsContract.Document.COLUMN_MIME_TYPE, mimeType)
        row.add(DocumentsContract.Document.COLUMN_LAST_MODIFIED, file.lastModified())
        row.add(DocumentsContract.Document.COLUMN_FLAGS, finalFlags)
    }

    private fun getMimeType(file: File): String {
        if (file.isDirectory) {
            return DocumentsContract.Document.MIME_TYPE_DIR
        }
        val name = file.name
        val lastDot = name.lastIndexOf('.')
        if (lastDot >= 0) {
            val extension = name.substring(lastDot + 1).lowercase()
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
            if (mime != null) return mime
        }
        return "application/octet-stream"
    }
}
