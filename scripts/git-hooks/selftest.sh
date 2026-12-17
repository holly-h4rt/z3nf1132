#!/bin/sh
# ═════════════════════════════════════════════════════════════════════════════
# pre-commit hook self-test
#   Verify in an **isolated temporary repository** that the hook blocks what it should
#   block and allows what it should allow; never touches the Z3nF113 repository itself.
#   Run this after changing pre-commit (a broken hook blocks everyone's commits):
#
#       sh scripts/git-hooks/selftest.sh
#
#   Exit code 0 = all expectations passed.
# ═════════════════════════════════════════════════════════════════════════════

here=${0%/*}
# Convert to an absolute path: we cd into a temporary repository later, so a relative path would break (and dirname may not be on PATH).
case "$here" in
  /*) : ;;
  *) here="$(pwd)/$here" ;;
esac
hook="$here/pre-commit"

tmp_base=${TMPDIR:-/tmp}
w="$tmp_base/zf_precommit_selftest_$$"
rm -rf "$w"
mkdir -p "$w/lib/core"
cd "$w" || exit 9

git init -q
git config user.email selftest@local
git config user.name selftest
git config core.autocrlf false

cat > lib/core/utils.dart <<'DART'
class FileUtils {
  static int a() => 1;
}
DART
cat > lib/b.dart <<'DART'
void f() { FileUtils.a(); }
DART
git add -A
git commit -q -m init

fail=0

check() {
  desc="$1"
  expect="$2"
  sh "$hook" >/dev/null 2>&1
  code=$?
  if [ "$code" -eq "$expect" ]; then
    echo "PASS  $desc (exit=$code)"
  else
    echo "FAIL  $desc - expected exit=$expect, got exit=$code"
    fail=1
  fi
}

echo "--- Scenario C: complete index (references and definitions are both in the index)"
check "should allow" 0

echo "--- Scenario A: only the caller is staged; the new method definition stays in the working tree (= shape of the 368a5fe incident)"
cat > lib/core/utils.dart <<'DART'
class FileUtils {
  static int a() => 1;
  static int c() => 3;
}
DART
cat > lib/b.dart <<'DART'
void f() { FileUtils.a(); FileUtils.c(); }
DART
git add lib/b.dart
check "should block" 1

echo "--- Scenario B: stage the definition file too"
git add lib/core/utils.dart
check "should allow" 0

echo "--- Scenario D: the reference is a constant/field (not a method) - early versions misreported it as undefined and blocked normal commits"
cat > lib/core/utils.dart <<'DART'
class FileUtils {
  static int a() => 1;
  static int c() => 3;
  static const List<String> exts = ['.apk'];
}
DART
cat > lib/b.dart <<'DART'
void f() { FileUtils.a(); FileUtils.c(); if (FileUtils.exts.isEmpty) {} }
DART
git add lib/core/utils.dart lib/b.dart
check "should allow (constant definition is already in the index)" 0

echo "--- Scenario E: the constant definition stays in the working tree, only the caller is staged -> should still block"
cat > lib/core/utils.dart <<'DART'
class FileUtils {
  static int a() => 1;
  static int c() => 3;
}
DART
git add lib/core/utils.dart
check "should block" 1

cd /
rm -rf "$w"

if [ "$fail" -eq 0 ]; then
  echo "All checks passed ✅"
else
  echo "Some checks failed ❌"
fi
exit "$fail"
