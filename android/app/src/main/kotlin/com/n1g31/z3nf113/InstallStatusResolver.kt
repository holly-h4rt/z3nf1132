package com.n1g31.z3nf113

import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import java.io.File
import java.util.zip.ZipFile

/**
 * Installation package "installed/not installed" judgment (**strict mode**).
 *
 * Judgment caliber: **Package name + Version number + Architecture** Only if the three are consistent at the same time is it considered "installed".
 * When a certain dimension cannot be retrieved from either side → **Skip the dimension** (it is better to be relaxed than to falsely report "not installed").
 *
 * Why version + architecture is needed: `flutter build apk --split-per-abi` will produce the same package name,
 * Multiple APK of the same versionName, differing only in ABI (arm64-v8a / armeabi-v7a / x86_64).
 * Comparing only the package names will cause **all** of these three files to display "Installed", which is inconsistent with user expectations.
 * (Note: Flutter's split-per-abi will also add an offset to the **versionCode** of each ABI.
 * arm64 / v7a / x86_64 are different from each other - this is actually additional evidence for the "architectural distinction".)
 *
 * Data source (**all public API** visible at compile time in android.jar):
 * - Candidate file: `getPackageArchiveInfo` Get package name / versionName / versionCode;
 * `lib/<abi>/` The directory name is ABI.
 * - Installed applications: `getInstalledApplications` takes `ApplicationInfo.nativeLibraryDir`;
 * Version (name + code) is lazy`getPackageInfo` by package name and cached.
 *
 * ⚠️ `ApplicationInfo.primaryCpuAbi` / `secondaryCpuAbi` ** is @hide, not in android.jar,
 * The use of ** is prohibited (if used, `Unresolved reference` will be reported when the user builds it). Therefore the schema can only be derived from the public
 * `nativeLibraryDir` Final directory name derivation, and this can only get ABI **short name** (`arm64` / `arm` /
 * `x86_64`...), the candidate file gets the **full name** (`arm64-v8a` / `armeabi-v7a`...)
 * ⇒ Both sides are normalized according to their own writing methods and then compared. **Both writing methods are tolerated** (see [abiMatches]).
 *
 * The return code is consistent with the Dart side `InstallStatusService` convention:
 * `1` = Installed, `0` = Not installed, `-1` = Unable to determine (no logo is displayed on the Dart side).
 */
internal object InstallStatusResolver {

    /** Installed. */
    const val INSTALLED = 1

    /** Not installed (the package name does not match, or the version/architecture does not match). */
    const val NOT_INSTALLED = 0

    /** Unable to determine: the file does not exist, the extension is not recognized, the package name cannot be read, the container is damaged, etc. */
    const val UNKNOWN = -1

    /** A small metadata entry in the clear text of the package name may appear in the bundle (.xapk/.apks/.apkm/.aab) (always lowercase). */
    private val bundleMetaEntries = arrayOf(
        "manifest.json",
        "info.json",
        "meta.json",
        "toc.pb",
        "bundleconfig.pb",
        "base/manifest/androidmanifest.xml",
        "androidmanifest.xml",
    )

    /** A package name token in the form com.example.app. */
    private val packageTokenRegex =
        Regex("[A-Za-z][A-Za-z0-9_]*(?:\\.[A-Za-z][A-Za-z0-9_]*)+")

    /** The version number key in the metadata (JSON form, such as xapk's manifest.json). */
    private val metaVersionCodeRegex = Regex("\"version_?code\"\\s*:\\s*\"?(\\d{1,18})\"?")

    /** Version name key in metadata (form JSON). */
    private val metaVersionNameRegex = Regex("\"version_?name\"\\s*:\\s*\"([^\"]{1,64})\"")

    /**
     * **All common ways of writing** known ABI → Flat canonical name (remove `-` / `_` and lowercase).
     *
     * The order is important: **more specific writing must come first** - `x86_64` / `x8664` should precede `x86`,
     * `armeabi-v7a` / `armeabiv7a` precede `armeabi`. After hitting, the interval will be masked (see [abisInName]),
     * So `config.x86_64.apk` will not be counted as x86 at the same time.
     */
    private val abiSpellings: List<Pair<String, String>> = listOf(
        "arm64-v8a" to "arm64v8a",
        "arm64_v8a" to "arm64v8a",
        "arm64v8a" to "arm64v8a",
        "armeabi-v7a" to "armeabiv7a",
        "armeabi_v7a" to "armeabiv7a",
        "armeabiv7a" to "armeabiv7a",
        "x86_64" to "x8664",
        "x8664" to "x8664",
        "riscv64" to "riscv64",
        "mips64" to "mips64",
        "armeabi" to "armeabi",
        "x86" to "x86",
        "mips" to "mips",
    )

    /** A version number (name + code); if any item cannot be obtained, leave it blank / 0. */
    private class AppVersion(val name: String, val code: Long) {
        companion object {
            val UNKNOWN = AppVersion("", 0L)
        }
    }

    /**
     * Batch judgment. Return `path -> status`.
     *
     * The installed application table is enumerated only once within a batch call; the version number is lazily queried and cached based on the package name.
     */
    fun resolveAll(pm: PackageManager, paths: List<String>): HashMap<String, Int> {
        val out = HashMap<String, Int>(paths.size * 2)
        if (paths.isEmpty()) return out

        val installed = HashMap<String, ApplicationInfo>()
        try {
            for (ai in pm.getInstalledApplications(0)) {
                installed[ai.packageName] = ai
            }
        } catch (_: Exception) {
            // Enumeration failed (very rare) ⇒ always "unable to determine" and no logo is displayed on the interface.
            for (path in paths) out[path] = UNKNOWN
            return out
        }

        val cache = HashMap<String, AppVersion>()
        for (path in paths) {
            out[path] = resolveOne(pm, installed, cache, path)
        }
        return out
    }

    /**
     * Remove the sequence-number suffix added by IM (QQ / WeChat / TIM): `app.xapk.1` → `app.xapk`.
     *
     * The rules are exactly the same as the Dart side `lib/core/im_suffix.dart`: 1~4 pure digits at the end, no leading zeros,
     * And it will only be stripped if there is an extension before the dot (`.001` is divided into volumes / `README.1` is not moved).
     *
     * ⚠️ and `MainActivity.stripImAppendedSuffix` are **two implementations** of the same rule
     * (It's private over there, and `getApkIcon` is in use). When changing the rules, you must change both places and synchronize the Dart side.
     */
    fun stripImAppendedSuffix(path: String): String {
        val dot = path.lastIndexOf('.')
        if (dot <= 0 || dot == path.length - 1) return path
        val tail = path.substring(dot + 1)
        if (tail.length > 4) return path
        if (tail[0] == '0') return path
        if (!tail.all { it in '0'..'9' }) return path
        if (!path.substring(0, dot).contains('.')) return path
        return path.substring(0, dot)
    }

    private fun resolveOne(
        pm: PackageManager,
        installed: Map<String, ApplicationInfo>,
        cache: MutableMap<String, AppVersion>,
        path: String,
    ): Int {
        return try {
            if (!File(path).exists()) return UNKNOWN
            val lower = stripImAppendedSuffix(path.lowercase())
            val dot = lower.lastIndexOf('.')
            if (dot < 0) return UNKNOWN
            when (lower.substring(dot + 1)) {
                "apk" -> resolveApk(pm, installed, cache, path)
                "xapk", "apks", "apkm", "aab" -> resolveBundle(pm, installed, cache, path)
                else -> UNKNOWN
            }
        } catch (_: Exception) {
            UNKNOWN
        }
    }

    /** `.apk`: package name + version number + ABI (the latter is read from the `lib/<abi>/` directory name in the zip). */
    private fun resolveApk(
        pm: PackageManager,
        installed: Map<String, ApplicationInfo>,
        cache: MutableMap<String, AppVersion>,
        path: String,
    ): Int {
        val info = archiveInfo(pm, path) ?: return UNKNOWN
        val pkg = info.packageName
        if (pkg.isNullOrEmpty()) return UNKNOWN
        val ai = installed[pkg] ?: return NOT_INSTALLED

        if (!versionMatches(AppVersion(info.versionName.orEmpty(), longVersionCode(info)),
                installedVersion(pm, pkg, cache))) {
            return NOT_INSTALLED
        }
        if (!abiMatches(apkAbis(path), ai.nativeLibraryDir)) return NOT_INSTALLED
        return INSTALLED
    }

    /**
     * `.xapk/.apks/.apkm/.aab`: Scan the small metadata entries in the container to get the package name, and then look at the ABI/version that can be recognized in the container.
     *
     * Metadata scanning does not have to extract `base.apk` (especially important for xapks of several hundred MB).
     * ABI clue comes from split filename (`config.arm64_v8a.apk` / `base-arm64-v8a.apk`) or
     * `.aab`'s `base/lib/<abi>/` path; if neither is available, skip the ABI check.
     */
    private fun resolveBundle(
        pm: PackageManager,
        installed: Map<String, ApplicationInfo>,
        cache: MutableMap<String, AppVersion>,
        path: String,
    ): Int {
        if (installed.isEmpty()) return UNKNOWN
        return try {
            ZipFile(path).use { zip ->
                var readAny = false
                var matchedPkg: String? = null
                var metaName = ""
                var metaCode = 0L
                val fileAbis = LinkedHashSet<String>()

                val entries = zip.entries()
                while (entries.hasMoreElements()) {
                    val entry = entries.nextElement()
                    val lowerName = entry.name.lowercase()

                    // ABI Clue: Collect first regardless of metadata entries (split filename/lib path of aab).
                    collectBundleAbi(lowerName, fileAbis)

                    if (lowerName !in bundleMetaEntries) continue
                    if (entry.size > 4L * 1024 * 1024) continue
                    readAny = true
                    // ISO-8859-1 is a 1:1 mapping of bytes, and the ASCII package name token is retained as it is and will not be lost due to encoding.
                    val text = zip.getInputStream(entry).use {
                        it.readBytes().toString(Charsets.ISO_8859_1)
                    }
                    if (matchedPkg == null) {
                        for (m in packageTokenRegex.findAll(text)) {
                            if (installed.containsKey(m.value)) {
                                matchedPkg = m.value
                                break
                            }
                        }
                    }
                    if (metaCode <= 0L) {
                        metaCode = metaVersionCodeRegex.find(text)
                            ?.groupValues?.get(1)?.toLongOrNull() ?: 0L
                    }
                    if (metaName.isEmpty()) {
                        metaName = metaVersionNameRegex.find(text)
                            ?.groupValues?.get(1).orEmpty()
                    }
                }

                val pkg = matchedPkg ?: return if (readAny) NOT_INSTALLED else UNKNOWN
                val ai = installed[pkg] ?: return UNKNOWN

                // Version: If there is one in the container metadata, compare it, if not, skip it (.apks/.apkm and toc.pb are protobuf,
                // Unable to get the plaintext key name - this is a known limitation, at this time it degrades to a "package name + architecture" judgment).
                if (!versionMatches(AppVersion(metaName, metaCode),
                        installedVersion(pm, pkg, cache))) {
                    return NOT_INSTALLED
                }
                if (!abiMatches(fileAbis, ai.nativeLibraryDir)) return NOT_INSTALLED
                INSTALLED
            }
        } catch (_: Exception) {
            UNKNOWN
        }
    }

    // --------------------------------------------------------------- Version number

    /**
     * Version number comparison (strict): `versionName` and `versionCode` must be equal as long as ** can be obtained on both sides.
     *
     * Cannot be obtained from either side (name is empty / code <= 0) → Skip this item to avoid misjudgment of "cannot read" as "different versions".
     */
    private fun versionMatches(file: AppVersion, app: AppVersion): Boolean {
        val fn = file.name.trim()
        val an = app.name.trim()
        if (fn.isNotEmpty() && an.isNotEmpty() && fn != an) return false
        if (file.code > 0L && app.code > 0L && file.code != app.code) return false
        return true
    }

    private fun archiveInfo(pm: PackageManager, path: String): PackageInfo? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageArchiveInfo(path, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageArchiveInfo(path, 0)
        }

    private fun longVersionCode(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }

    /** Version of the installed application (cached by package name; cannot read [AppVersion.UNKNOWN]). */
    private fun installedVersion(
        pm: PackageManager,
        pkg: String,
        cache: MutableMap<String, AppVersion>,
    ): AppVersion {
        cache[pkg]?.let { return it }
        val v = try {
            val pi = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageInfo(pkg, 0)
            }
            @Suppress("DEPRECATION")
            AppVersion(pi.versionName.orEmpty(), longVersionCode(pi))
        } catch (_: Exception) {
            AppVersion.UNKNOWN
        }
        cache[pkg] = v
        return v
    }

    // ------------------------------------------------------------------ Architecture

    /**
     * ABI Compare. **If either side cannot be obtained, skip it** (return true):
     * - `fileAbis` is empty ⇒ This package does not have a native library (such as pure Java's APK), and there is no ABI subcontracting problem;
     * - `libDir` is empty/unrecognized ⇒ The installed application does not have native libraries.
     *
     * The "unrecognizable" secret is very important: the last directory name of `nativeLibraryDir` is not controllable by us.
     * Stable contract (commonly `arm64` / `arm` / `x86` / `x86_64`, but the system application may be `lib64` and so on),
     * Therefore, both naming conventions are tolerated. If you really can't recognize it, just give up this dimension instead of reporting "not installed".
     */
    private fun abiMatches(fileAbis: Set<String>, libDir: String?): Boolean {
        if (fileAbis.isEmpty()) return true
        val seg = lastPathSegment(libDir) ?: return true
        // ① The directory name itself is ABI full name (arm64-v8a / armeabi-v7a / x86_64...)
        val byFullName = abisInName(seg)
        if (byFullName.isNotEmpty()) {
            for (f in byFullName) if (fileAbis.contains(f)) return true
            return false
        }
        // ② The directory name is ABI short name (arm64/arm/x86_64...)
        val byShortName = flatsOfShortAbi(seg)
        if (byShortName.isNotEmpty()) {
            for (f in byShortName) if (fileAbis.contains(f)) return true
            return false
        }
        // ③ Unrecognized ⇒ Skip ABI check
        return true
    }

    /** Take the last segment of the path and lowercase it (`/data/app/.../lib/arm64` → `arm64`). */
    private fun lastPathSegment(path: String?): String? {
        if (path.isNullOrEmpty()) return null
        val s = path.trimEnd('/')
        if (s.isEmpty()) return null
        val idx = s.lastIndexOf('/')
        val seg = (if (idx >= 0) s.substring(idx + 1) else s).lowercase()
        return seg.ifEmpty { null }
    }

    /** ABI **Short Name** (`nativeLibraryDir` last paragraph) → Acceptable set of flat full names. Unrecognized returns an empty set. */
    private fun flatsOfShortAbi(seg: String): Set<String> = when (seg) {
        "arm64" -> setOf("arm64v8a")
        "arm" -> setOf("armeabiv7a", "armeabi")
        "x86_64", "x8664" -> setOf("x8664")
        "x86" -> setOf("x86")
        "riscv64" -> setOf("riscv64")
        "mips64" -> setOf("mips64")
        "mips" -> setOf("mips")
        else -> emptySet()
    }

    /** Read the `lib/<abi>/` directory name in a APK zip and return a set of flat canonical names. */
    private fun apkAbis(path: String): Set<String> {
        val out = LinkedHashSet<String>()
        try {
            ZipFile(path).use { zip ->
                val entries = zip.entries()
                var guard = 0
                while (entries.hasMoreElements() && guard < 200_000) {
                    guard++
                    val name = entries.nextElement().name.lowercase()
                    if (!name.startsWith("lib/")) continue
                    val rest = name.substring(4)
                    val slash = rest.indexOf('/')
                    if (slash <= 0) continue
                    out.addAll(abisInName(rest.substring(0, slash)))
                }
            }
        } catch (_: Exception) {
            // Unable to read zip (corrupted/no permission) ⇒ Empty set ⇒ Upper layer skips ABI check.
        }
        return out
    }

    /** Collect ABI:`lib/<abi>/` paths, and split file names such as `config.<abi>.apk` from container entry names. */
    private fun collectBundleAbi(lowerName: String, out: MutableSet<String>) {
        val segs = lowerName.split('/')
        // ① `lib/<abi>/...` (.aab and unpacked APK)
        for (i in 0 until segs.size - 1) {
            if (segs[i] == "lib") out.addAll(abisInName(segs[i + 1]))
        }
        // ② split file name (config.arm64_v8a.apk / base-arm64-v8a.apk /...)
        val file = segs[segs.size - 1]
        if (!file.endsWith(".apk")) return
        out.addAll(abisInName(file.substring(0, file.length - 4)))
    }

    /**
     * Finds ABI token in a name, returning a collection of flat canonical names.
     *
     * Two constraints ensure no misjudgment:
     * 1. **Boundary** requirements - both sides of the token must be the beginning/end of the string or `.` `_` `-` spaces,
     * So `x86tools` won't hit x86;
     * 2. **Hit and cover** ——The hit range is replaced by `#` (non-boundary characters),
     * So after `x86_64` hits, `x86` inside will not be counted again.
     */
    private fun abisInName(name: String): Set<String> {
        if (name.isEmpty()) return emptySet()
        var s = name.lowercase()
        val found = LinkedHashSet<String>()
        for ((spelling, flat) in abiSpellings) {
            var from = 0
            while (true) {
                val at = s.indexOf(spelling, from)
                if (at < 0) break
                val end = at + spelling.length
                if (isAbiBoundary(s, at - 1) && isAbiBoundary(s, end)) {
                    found.add(flat)
                    s = s.substring(0, at) + "#".repeat(spelling.length) + s.substring(end)
                    break
                }
                from = at + 1
            }
        }
        return found
    }

    private fun isAbiBoundary(s: String, index: Int): Boolean {
        if (index < 0 || index >= s.length) return true
        return when (s[index]) {
            '.', '_', '-', ' ' -> true
            else -> false
        }
    }
}
