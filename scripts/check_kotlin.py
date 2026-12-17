"""Compile the given Kotlin files with kotlin-compiler-embeddable from the Gradle cache.

Why this exists: this project's rule is that native Kotlin changes can only be verified by
a real device build, because `flutter analyze` does not cover Kotlin at all. A @hide API
has slipped through to a release build before (and a manual user build is very expensive).
With this script, native changes can be **compiled locally first**, catching syntax errors,
missing APIs, and wrong argument counts before they reach a build.

Usage:
    python scripts/check_kotlin.py <file1.kt> [file2.kt ...]

Exit code 0 = compilation passed.
"""
import glob
import os
import subprocess
import sys

CACHE = r"C:\Users\admin\.gradle\caches\modules-2\files-2.1"
# Plugin version used by android/settings.gradle.kts; prefer it, but the cache may not have all four modules.
KOTLIN_VERSION = "2.3.20"
# Runtime dependencies that kotlin-compiler-embeddable cannot run without.
KOTLIN_MODULES = ("kotlin-compiler-embeddable", "kotlin-stdlib",
                  "kotlin-reflect", "kotlin-script-runtime")
ANDROID_JAR = r"D:\dev\android-sdk\platforms\android-37.0\android.jar"
OUT_DIR = r"C:\Users\admin\AppData\Local\Temp\zf_kotlin_check"


def _version_key(v: str):
    import re
    return tuple(int(x) if x.isdigit() else 0 for x in re.split(r"[.\-]", v))


def pick_kotlin_version() -> str:
    """Pick a version that has all four compiler runtime dependencies.

    The local cache has no kotlin-reflect 2.3.20 (the version declared by the project);
    forcing 2.3.20 makes the compiler fail at startup with NoClassDefFoundError. The
    compiler and reflect must be the **same version**, otherwise binary incompatibility
    may occur, so fall back to the highest version with all four modules present
    (2.2.21 on this machine). The fallback only affects syntax/API verification, not the
    capabilities of the code being compiled.
    """
    def complete(v: str) -> bool:
        return all(
            os.path.isdir(os.path.join(CACHE, "org.jetbrains.kotlin", m, v))
            for m in KOTLIN_MODULES
        )

    if complete(KOTLIN_VERSION):
        return KOTLIN_VERSION
    versions = set()
    for m in KOTLIN_MODULES:
        d = os.path.join(CACHE, "org.jetbrains.kotlin", m)
        if os.path.isdir(d):
            versions |= set(os.listdir(d))
    cands = [v for v in versions if complete(v)]
    if not cands:
        raise SystemExit("!! No cached Kotlin version has all four runtime modules; cannot verify locally")
    return sorted(cands, key=_version_key)[-1]


def find_jar(group: str, module: str, version: str, name_part: str) -> str:
    """The cache layout is <group>/<module>/<version>/[<sha1>/]<file>.jar - the sha1 level
    is optional (Kotlin artifacts have one level, io.flutter artifacts have two), so a
    recursive glob catches all of them."""
    pat = os.path.join(CACHE, group, module, version, "**", "*.jar")
    hits = [p for p in glob.glob(pat, recursive=True)
            if "sources" not in p and name_part in os.path.basename(p)]
    if not hits:
        raise SystemExit(f"!! jar not found: {group}/{module}/{version}/{name_part}")
    return hits[0]


def main() -> int:
    # --syntax-only: fallback mode for large files whose classpath cannot be assembled
    #   (MainActivity.kt references the R class, various AARs, plugin classes, ...).
    #   It ignores "symbol not found" errors caused by a missing classpath and reports
    #   only **real syntax/structure errors**.
    argv = sys.argv[1:]
    syntax_only = "--syntax-only" in argv
    emit_path = None
    srcs = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--emit":
            i += 1
            emit_path = argv[i] if i < len(argv) else None
        elif not a.startswith("--"):
            srcs.append(a)
        i += 1
    if not srcs:
        raise SystemExit("Usage: python scripts/check_kotlin.py [--syntax-only] "
                         "[--emit out.txt] <file.kt> [...]")
    for s in srcs:
        if not os.path.isfile(s):
            raise SystemExit(f"!! source file does not exist: {s}")

    kv = pick_kotlin_version()
    compiler = find_jar("org.jetbrains.kotlin", "kotlin-compiler-embeddable",
                        kv, "kotlin-compiler-embeddable")
    stdlib = find_jar("org.jetbrains.kotlin", "kotlin-stdlib",
                      kv, "kotlin-stdlib")
    embedding = find_jar("io.flutter", "flutter_embedding_release", "*",
                         "flutter_embedding_release")
    if not os.path.isfile(ANDROID_JAR):
        raise SystemExit(f"!! android.jar does not exist: {ANDROID_JAR}")

    os.makedirs(OUT_DIR, exist_ok=True)
    classpath = ";".join([stdlib, ANDROID_JAR, embedding])

    # The compiler process itself needs a set of runtime dependencies
    # (stdlib / reflect / script-runtime ...); a missing one causes NoClassDefFoundError.
    # Pull every jar of the same org.jetbrains.kotlin version from the cache - this is
    # separate from -classpath (the dependencies of the **code being compiled**).
    runtime_cp = [compiler]
    kotlin_root = os.path.join(CACHE, "org.jetbrains.kotlin")
    for mod in sorted(os.listdir(kotlin_root)) if os.path.isdir(kotlin_root) else []:
        vdir = os.path.join(kotlin_root, mod, kv)
        if not os.path.isdir(vdir):
            continue
        for jar in glob.glob(os.path.join(vdir, "**", "*.jar"), recursive=True):
            base = os.path.basename(jar)
            if "sources" in base or "javadoc" in base:
                continue
            if jar not in runtime_cp:
                runtime_cp.append(jar)
    # Other compiler runtime dependencies (annotations / coroutines / trove4j ...):
    # pull the newest jar of each module from the cache.
    extra_modules = [
        ("org.jetbrains", "annotations"),
        # Note the -jvm suffix (Kotlin multiplatform artifacts only publish jars here)
        ("org.jetbrains.kotlinx", "kotlinx-coroutines-core-jvm"),
        ("org.jetbrains.intellij.deps", "trove4j"),
    ]
    for group, module in extra_modules:
        root = os.path.join(CACHE, group, module)
        if not os.path.isdir(root):
            continue
        versions = sorted(os.listdir(root), key=_version_key)
        for v in reversed(versions):  # newest first; use the first version with a jar
            jars = [j for j in glob.glob(os.path.join(root, v, "**", "*.jar"),
                                         recursive=True)
                    if "sources" not in j and "javadoc" not in j]
            if jars:
                runtime_cp.extend(j for j in jars if j not in runtime_cp)
                break

    cmd = [
        "java", "-cp", ";".join(runtime_cp),
        "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
        *srcs,
        "-classpath", classpath,
        "-d", OUT_DIR,
        "-jvm-target", "17",
        # Dependencies are provided explicitly via -classpath, so disable the three
        # meaningless "look for stdlib/reflect in the Kotlin home" warnings.
        "-no-stdlib", "-no-reflect",
        "-nowarn",
    ]
    if kv != KOTLIN_VERSION:
        print("== Note: project declares %s, but kotlin-reflect is missing from the cache; verifying with %s"
              % (KOTLIN_VERSION, kv))
    print("== kotlinc(embeddable) %s" % kv)
    for s in srcs:
        print("   src:", os.path.basename(s))
    print("   android.jar:", ANDROID_JAR)
    proc = subprocess.run(cmd, capture_output=True, text=True,
                          encoding="utf-8", errors="replace")
    out = (proc.stdout or "") + (proc.stderr or "")
    lines = [ln.rstrip() for ln in out.splitlines() if ln.strip()]
    errors = [ln for ln in lines if ": error:" in ln]
    exceptions = [ln for ln in lines if "exception:" in ln.lower()]

    # "Symbol not found" usually means a missing classpath entry, not a code error.
    MISSING_SYMBOL = ("unresolved reference", "cannot access", "cannot infer",
                      "not enough information to infer", "cannot find a parameter",
                      "cannot find symbol")
    real_errors = [ln for ln in errors
                   if not any(m in ln.lower() for m in MISSING_SYMBOL)]

    # --emit <file>: write error fingerprints (with paths and line/column removed) to
    # disk so they can be diffed against a baseline. This is the most reliable way to
    # check whether a change introduced new errors: for large files that cannot compile
    # locally (missing dependencies cause a pile of cascading errors), compare the
    # before/after error sets to show the change is harmless.
    if emit_path:
        import re
        fingerprints = sorted(set(re.sub(r"^.*?:\d+:\d+: ", "", e) for e in errors))
        with open(emit_path, "w", encoding="utf-8") as f:
            for fp in fingerprints:
                f.write(fp + "\n")
        print("== Error fingerprints written to %s (%d unique)" % (emit_path, len(fingerprints)))

    print("== %d errors (%d missing symbols, %d real errors)"
          % (len(errors), len(errors) - len(real_errors), len(real_errors)))
    if syntax_only:
        print("== --syntax-only: reporting real errors only (ignoring missing symbols)")
        show = real_errors
        code = 1 if (real_errors or exceptions) else 0
    else:
        show = errors
        code = proc.returncode
    for ln in (exceptions + show)[:60]:
        print("  " + ln)
    print("EXIT", code)
    return code


if __name__ == "__main__":
    sys.exit(main())
