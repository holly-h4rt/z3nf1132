package com.n1g31.z3nf113

import android.content.Context
import android.graphics.Typeface
import android.os.Build
import android.util.Log
import android.util.Xml
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.io.FileInputStream

/**
 * Read the "font currently used by the system" file path for Dart side to use FontLoader to register.
 *
 * Background: Flutter uses Skia/Impeller to render text instead of Android’s Typeface system.
 * Therefore, the fonts changed by the user in the system settings/theme are not valid for Flutter, and only the factory default will be used.
 * (Roboto / Noto) - This is why "Follow system font" only follows the factory default.
 *
 * Solution: Get the.ttf/.otf path of the current font in the system, and Dart reads the bytes and registers them as a custom family.
 * If the theme points to this family, it can truly follow the system theme font.
 *
 * Probing links (by priority):
 * 1. ROM system properties (common key names for Huawei / Honor / vivo / OPPO / Xiaomi);
 * 2. The current family name reflected by the Typeface instance/static table;
 * 3. Android 12+ FontManagerService (supports /data/fonts dynamic theme fonts);
 * 4. Static font configuration for each partition: /product/etc/fonts_customization.xml,
 * /system/etc/fonts.xml, /system/etc/fonts_vivo.xml, /data/fonts/fonts.xml, etc.;
 * 5. Finally, fall back to the static default font to avoid misjudgment of the Huawei machine as "only following the factory font".
 *
 * Also provided [resolveFactoryCjkFont]: Fixed factory CJK font as an explicit in-app font
 * Fallback, to prevent vivo from replacing sans-serif with the theme font, so that Chinese characters will still change with the theme.
 *
 * On any failure, null is returned, and the Dart side falls back to the system default font (without crashing).
 */
object SystemFontBridge {
    private const val CHANNEL = "com.n1g31.z3nf113/system_font"
    private const val TAG = "SystemFontBridge"

    private enum class SearchMode(val endTag: String, val files: List<String>) {
        PRODUCT(
            "fonts-modification",
            listOf(
                "/product/etc/fonts_customization.xml",
                "/vendor/etc/fonts_customization.xml",
                "/odm/etc/fonts_customization.xml",
            ),
        ),
        SYSTEM(
            "familyset",
            listOf("/system/etc/fonts.xml", "/product/etc/fonts.xml"),
        ),
        VIVO(
            "familyset",
            listOf("/system/etc/fonts_vivo.xml", "/vendor/etc/fonts_vivo.xml"),
        ),
        MIUI(
            "familyset",
            listOf("/system/etc/fonts_miui.xml", "/product/etc/fonts_miui.xml"),
        ),
        DATA(
            "familyset",
            listOf("/data/fonts/fonts.xml", "/data/fonts/font_fallback.xml"),
        ),
    }

    private data class RecurRes(val font: String?, val needResearch: Boolean = true)

    private val fontDirs = listOf(
        "/system/fonts",
        "/product/fonts",
        "/vendor/fonts",
        "/odm/fonts",
        "/data/fonts/files",
    )

    fun register(messenger: BinaryMessenger, context: Context) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "getFontPath" -> result.success(resolveCurrentFont(context))
                "getFontPaths" -> result.success(
                    mapOf<String, String?>(
                        "system" to resolveCurrentFont(context),
                        "cjkFallback" to resolveFactoryCjkFont(),
                    ),
                )
                else -> result.notImplemented()
            }
        }
    }

    // ---------------------------------------------------------------------
    // Current system theme font
    // ---------------------------------------------------------------------

    private fun resolveCurrentFont(context: Context): String? {
        val candidates = LinkedHashSet<String>()
        candidates.addAll(propertyCandidates())
        candidates.addAll(typefaceFamilyNames())
        configBodyFamilyName(context)?.let { candidates.add(it) }
        // Common aliases are covered; put them last to avoid covering up the more precise ROM family name.
        candidates.addAll(listOf("sans-serif", "body", "sans-serif-medium"))

        for (candidate in candidates) {
            val trimmed = candidate.trim()
            if (trimmed.isEmpty()) continue
            Log.d(TAG, "try candidate: $trimmed")
            val path = resolveCandidate(trimmed)
            if (path != null) {
                Log.i(TAG, "resolved current font: $path (from $trimmed)")
                return path
            }
        }

        // Static configuration of default font: used only when the theme font is not available from above.
        recursiveFontSearch(SearchMode.SYSTEM, null)?.let { name ->
            val path = resolveFileName(name)
            if (path != null) {
                Log.w(TAG, "fallback to static default font: $path")
                return path
            }
        }
        return null
    }

    /** The attribute may be the full path/file name/family name/alias, which can be parsed here. */
    private fun resolveCandidate(candidate: String): String? {
        if (candidate.startsWith("/")) {
            return if (File(candidate).exists()) candidate else null
        }
        resolveFileName(candidate)?.let { return it }

        fontManagerPath(candidate)?.let { return it }

        for (mode in listOf(SearchMode.PRODUCT, SearchMode.SYSTEM, SearchMode.VIVO, SearchMode.MIUI, SearchMode.DATA)) {
            val found = recursiveFontSearch(mode, candidate)
            if (!found.isNullOrEmpty()) {
                resolveFileName(found)?.let { return it }
            }
        }
        return null
    }

    private fun resolveFileName(name: String): String? {
        for (dir in fontDirs) {
            val file = File(dir, name)
            if (file.exists()) return file.absolutePath
        }
        // Occasionally, relative paths with directories are written in the configuration.
        if (name.contains("/")) {
            val file = File(name)
            if (file.exists()) return file.absolutePath
        }
        return null
    }

    /** Reflection reads the common ROM font properties; the value may be a path, filename, or family name. */
    private fun propertyCandidates(): List<String> {
        val keys = listOf(
            "ro.sys.font.family", "persist.sys.font", "sys.font.family",
            "ro.config.font", "ro.config.fontfamily", "ro.product.font",
            "vendor.sys.font.family", "persist.sys.font.family", "persist.sys.font.path",
            // Huawei / Honor
            "ro.config.hw_font", "persist.hw.font.family", "ro.huawei.font.family",
            "sys.hw.font", "persist.sys.hw.font", "ro.config.hw_font_family",
            // vivo / OPPO / Xiaomi
            "ro.vivo.font.family", "persist.vivo.font.family",
            "ro.oppo.font.family", "persist.oppo.font.family",
            "ro.miui.font.family", "persist.miui.font.family",
        )
        val out = LinkedHashSet<String>()
        for (key in keys) {
            val value = systemProperty(key) ?: continue
            // Some ROM are written as "fontName|fontFile" or separated by commas.
            value.split('|', ',', ';').map { it.trim() }.filter { it.isNotEmpty() }.forEach { out.add(it) }
        }
        return out.toList()
    }

    private fun systemProperty(key: String): String? {
        return try {
            val cls = Class.forName("android.os.SystemProperties")
            val get = cls.getDeclaredMethod("get", String::class.java)
            get.isAccessible = true
            get.invoke(null, key) as? String
        } catch (_: Exception) {
            null
        }
    }

    /** Reflect the currently used family name from Typeface.DEFAULT (compatible with Android 12 and below). */
    private fun typefaceFamilyNames(): List<String> {
        val out = LinkedHashSet<String>()
        if (Build.VERSION.SDK_INT >= 34) {
            try {
                Typeface.DEFAULT.systemFontFamilyName?.toString()?.let { out.add(it) }
            } catch (e: Exception) {
                Log.w(TAG, "API34 systemFontFamilyName failed: ${e.message}")
            }
        }
        for (fieldName in listOf("mFamilyName", "mSystemFontFamilyName", "mFontFamilyName", "mFamily")) {
            try {
                val field = Typeface::class.java.getDeclaredField(fieldName)
                field.isAccessible = true
                when (val value = field.get(Typeface.DEFAULT)) {
                    is CharSequence -> out.add(value.toString())
                    is String -> out.add(value)
                }
            } catch (_: Exception) {
            }
        }
        // The key of sSystemFontMap is the family name; find the item whose value is the same native instance as DEFAULT.
        try {
            val field = Typeface::class.java.getDeclaredField("sSystemFontMap")
            field.isAccessible = true
            val map = field.get(null) as? Map<*, *> ?: emptyMap<Any?, Any?>()
            val defaultNative = nativeInstance(Typeface.DEFAULT)
            for ((key, value) in map) {
                val same = value === Typeface.DEFAULT ||
                    value === Typeface.DEFAULT_BOLD ||
                    (defaultNative != null && nativeInstance(value as? Typeface) == defaultNative)
                if (same && key != null) out.add(key.toString())
            }
        } catch (_: Exception) {
        }
        return out.toList()
    }

    private fun nativeInstance(typeface: Typeface?): Long? {
        if (typeface == null) return null
        for (fieldName in listOf("native_instance", "mNativeInstance")) {
            try {
                val field = Typeface::class.java.getDeclaredField(fieldName)
                field.isAccessible = true
                return when (val value = field.get(typeface)) {
                    is Number -> value.toLong()
                    else -> null
                }
            } catch (_: Exception) {
            }
        }
        return null
    }

    /** config_bodyFontFamily is usually a sans-serif, but the ROM part will point to a custom family. */
    private fun configBodyFamilyName(context: Context): String? {
        return try {
            val cls = Class.forName("com.android.internal.R\$string")
            val field = cls.getDeclaredField("config_bodyFontFamily")
            field.isAccessible = true
            val id = field.get(null) as? Int ?: return null
            val name = context.resources.getString(id).trim()
            name.ifEmpty { null }
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Android 12+ FontManagerService: Dynamically installed theme fonts are not written in fonts.xml,
     * The real file path can only be reflected from the FontManager / Font object.
     */
    private fun fontManagerPath(familyName: String?): String? {
        try {
            val cls = Class.forName("android.graphics.fonts.FontManager")
            val getInstance = cls.getDeclaredMethod("getInstance")
            getInstance.isAccessible = true
            val manager = getInstance.invoke(null) ?: return null

            if (!familyName.isNullOrEmpty()) {
                for (methodName in listOf("getSystemFontFamily", "getFontFamily")) {
                    try {
                        val method = cls.getDeclaredMethod(methodName, String::class.java)
                        method.isAccessible = true
                        val family = method.invoke(manager, familyName)
                        val path = pathFromFontFamily(family)
                        if (!path.isNullOrEmpty()) return path
                    } catch (_: Exception) {
                    }
                }
            }

            try {
                val method = cls.getDeclaredMethod("getFamilies")
                method.isAccessible = true
                val families = method.invoke(manager) as? Iterable<*> ?: return null
                for (family in families) {
                    val name = familyNameOf(family)
                    if (!familyName.isNullOrEmpty()) {
                        if (name != familyName) continue
                    } else if (name != "sans-serif" && name != "body") {
                        continue
                    }
                    val path = pathFromFontFamily(family)
                    if (!path.isNullOrEmpty()) return path
                }
            } catch (_: Exception) {
            }
        } catch (_: Exception) {
        }
        return null
    }

    private fun familyNameOf(family: Any?): String? {
        if (family == null) return null
        return try {
            val method = family.javaClass.getDeclaredMethod("getName")
            method.isAccessible = true
            method.invoke(family) as? String
        } catch (_: Exception) {
            null
        }
    }

    private fun pathFromFontFamily(family: Any?): String? {
        if (family == null) return null
        val getFont = try {
            val method = family.javaClass.getDeclaredMethod("getFont", Int::class.javaPrimitiveType)
            method.isAccessible = true
            method
        } catch (_: Exception) {
            return null
        }
        for (index in 0 until 8) {
            val font = try {
                getFont.invoke(family, index)
            } catch (_: Exception) {
                break
            } ?: break
            for (methodName in listOf("getFile", "getPath", "getOriginalPath")) {
                try {
                    val method = font.javaClass.getDeclaredMethod(methodName)
                    method.isAccessible = true
                    when (val value = method.invoke(font)) {
                        is File -> if (value.exists()) return value.absolutePath
                        is CharSequence -> {
                            val path = value.toString()
                            if (path.isNotEmpty() && File(path).exists()) return path
                        }
                    }
                } catch (_: Exception) {
                }
            }
        }
        return null
    }

    // ---------------------------------------------------------------------
    // Fixed factory CJK fallback
    // ---------------------------------------------------------------------

    /** Factory CJK fonts that do not follow themes and are not rewritten with ROM as an explicit fallback for in-app fonts. */
    private fun resolveFactoryCjkFont(): String? {
        val candidates = listOf(
            "/system/fonts/DroidSansFallback.ttf",
            "/system/fonts/DroidSansFallbackExt.ttf",
            "/system/fonts/NotoSansCJKsc-Regular.otf",
            "/system/fonts/NotoSansCJK-Regular.ttc",
            "/system/fonts/NotoSansCJKsc-VF.ttf",
            "/system/fonts/NotoSansSC-Regular.ttf",
            "/product/fonts/DroidSansFallback.ttf",
            "/product/fonts/NotoSansCJKsc-Regular.otf",
            "/product/fonts/NotoSansCJK-Regular.ttc",
            "/vendor/fonts/NotoSansCJK-Regular.ttc",
        )
        return candidates.firstOrNull { File(it).exists() }
    }

    // ---------------------------------------------------------------------
    // Font configuration XML resolution (alias may jump to multiple levels)
    // ---------------------------------------------------------------------

    private fun recursiveFontSearch(mode: SearchMode, fontName: String?): String? {
        var res = RecurRes(fontName, needResearch = true)
        var guard = 0
        while (res.needResearch && guard++ < 16) {
            res = fontSearch(mode, res.font)
        }
        return res.font
    }

    private fun fontSearch(mode: SearchMode, fontName: String?): RecurRes {
        for (path in mode.files) {
            val file = File(path)
            if (!file.exists()) continue
            try {
                FileInputStream(file).use { stream ->
                    val parser = Xml.newPullParser()
                    parser.setFeature(XmlPullParser.FEATURE_PROCESS_NAMESPACES, false)
                    parser.setInput(stream, null)
                    parser.nextTag()
                    val res = fontsParser(parser, mode.endTag, fontName)
                    if (!res.font.isNullOrEmpty()) return res
                }
            } catch (e: Exception) {
                Log.w(TAG, "parse $path failed: ${e.message}")
            }
        }
        return RecurRes(null, needResearch = false)
    }

    private fun fontsParser(parser: XmlPullParser, endTag: String, fontName: String?): RecurRes {
        var rightFamily = false
        var guard = 0
        while (guard++ < 20000) {
            val eventType = try {
                parser.next()
            } catch (_: Exception) {
                return RecurRes(null, needResearch = false)
            }
            if (eventType == XmlPullParser.END_DOCUMENT) return RecurRes(null, needResearch = false)
            if (eventType != XmlPullParser.START_TAG && eventType != XmlPullParser.END_TAG) continue
            val name = parser.name ?: continue

            if (fontName != null && name == "alias" && eventType == XmlPullParser.START_TAG &&
                fontName == parser.getAttributeValue(null, "name")
            ) {
                val actual = parser.getAttributeValue(null, "to")
                if (!actual.isNullOrEmpty()) return RecurRes(actual, needResearch = true)
            } else if (fontName != null && name == "family" && eventType == XmlPullParser.START_TAG &&
                fontName == parser.getAttributeValue(null, "name")
            ) {
                rightFamily = true
            } else if (rightFamily && name == "family" && eventType == XmlPullParser.END_TAG) {
                rightFamily = false
            } else if ((fontName != null && rightFamily || fontName == null) &&
                name == "font" && eventType == XmlPullParser.START_TAG &&
                parser.getAttributeValue(null, "style") in listOf(null, "normal") &&
                (fontName != null || parser.getAttributeValue(null, "weight") == "400")
            ) {
                parser.next()
                val text = parser.text?.trim()
                if (!text.isNullOrEmpty()) return RecurRes(text, needResearch = false)
            } else if (name == endTag && eventType == XmlPullParser.END_TAG) {
                return RecurRes(null, needResearch = false)
            }
        }
        return RecurRes(null, needResearch = false)
    }
}
