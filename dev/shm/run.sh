#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"

fail() {
    echo "dev/shm/run.sh: $*" >&2
    exit 1
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    else
        fail "no SHA-256 tool available"
    fi
}

COMMON_DIR=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
if [ -n "$COMMON_DIR" ]; then
    COMMON_ROOT=$(dirname -- "$COMMON_DIR")
else
    COMMON_ROOT=$ROOT
fi

XSH_BIN=${XSH_BIN:-}
XSHT_BIN=${XSHT_BIN:-}
for candidate in "$ROOT/.work/tools/xsh" "$COMMON_ROOT/.work/tools/xsh"; do
    if [ -z "$XSH_BIN" ] && [ -x "$candidate" ]; then
        XSH_BIN=$candidate
    fi
done
for candidate in "$ROOT/.work/tools/xsht" "$COMMON_ROOT/.work/tools/xsht"; do
    if [ -z "$XSHT_BIN" ] && [ -x "$candidate" ]; then
        XSHT_BIN=$candidate
    fi
done
[ -n "$XSH_BIN" ] && [ -x "$XSH_BIN" ] || fail "pinned xsh not found"
[ -n "$XSHT_BIN" ] && [ -x "$XSHT_BIN" ] || fail "pinned xsht not found"
XSH_VERSION=$("$XSH_BIN" --version 2>&1 | head -n 1)
XSHT_VERSION=$("$XSHT_BIN" --version 2>&1 | head -n 1)
case "$XSH_VERSION" in
    *be6de06694f173768f54a60d178e327a070ff3aa*) ;;
    *) fail "xsh is not the pinned revision: $XSH_VERSION" ;;
esac
case "$XSHT_VERSION" in
    *be6de06694f173768f54a60d178e327a070ff3aa*) ;;
    *) fail "xsht is not the pinned revision: $XSHT_VERSION" ;;
esac

SQLITE_DIR=
for candidate in \
    "$ROOT/.work/src/libsqlite3-sys-0.40.0/sqlite3" \
    "$COMMON_ROOT/.work/src/libsqlite3-sys-0.40.0/sqlite3"
do
    if [ -f "$candidate/sqlite3.c" ] && [ -f "$candidate/sqlite3.h" ]; then
        SQLITE_DIR=$candidate
        break
    fi
done
[ -n "$SQLITE_DIR" ] || fail "pinned sqlite3 amalgamation not found"
SQLITE_C_SHA=$(sha256_of "$SQLITE_DIR/sqlite3.c")
SQLITE_H_SHA=$(sha256_of "$SQLITE_DIR/sqlite3.h")
[ "$SQLITE_C_SHA" = "0c657666d819f261cc4007526ad57e1669de9949df7a8ea847aa284a2bf0ee52" ] || fail "sqlite3.c digest mismatch: $SQLITE_C_SHA"
[ "$SQLITE_H_SHA" = "d6c84557261893439b341d2e6c35187ae3ea24fbfd843ad94616f72d89242b8c" ] || fail "sqlite3.h digest mismatch: $SQLITE_H_SHA"

BIN="$ROOT/.work/tmp/shm/bin"
RUN="$ROOT/.work/tmp/shm/run"
OUT="$ROOT/.work/tmp/shm/out"
mkdir -p "$BIN" "$RUN" "$OUT"

CC_BIN=${CC:-cc}
SQLITE_DEFINE_FLAGS="-DSQLITE_CORE -DSQLITE_DEFAULT_FOREIGN_KEYS=1 -DSQLITE_ENABLE_API_ARMOR -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_FTS3 -DSQLITE_ENABLE_FTS3_PARENTHESIS -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_JSON1 -DSQLITE_ENABLE_LOAD_EXTENSION=1 -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_STAT4 -DSQLITE_SOUNDEX -DSQLITE_THREADSAFE=1 -DSQLITE_USE_URI -DHAVE_USLEEP=1 -DHAVE_ISNAN -D_POSIX_THREAD_SAFE_FUNCTIONS -DHAVE_LOCALTIME_R"
if [ ! -f "$BIN/sqlite3.o" ]; then
    "$CC_BIN" -O2 -w $SQLITE_DEFINE_FLAGS -I "$SQLITE_DIR" -c "$SQLITE_DIR/sqlite3.c" -o "$BIN/sqlite3.o" || fail "sqlite3.c compile failed"
fi
"$CC_BIN" -O2 -Wall -Wextra -Werror -I "$SQLITE_DIR" -c "$ROOT/dev/shm/helper.c" -o "$BIN/helper.o" || fail "helper compile failed"
if [ "$(uname -s)" = "Darwin" ]; then
    LINK_LIBS="-lm"
else
    LINK_LIBS="-lm -lpthread"
fi
"$CC_BIN" -O2 "$BIN/sqlite3.o" "$BIN/helper.o" -o "$BIN/shm_helper" $LINK_LIBS || fail "helper link failed"
HELPER_VERSION=$("$BIN/shm_helper" version) || fail "helper version query failed"
case "$HELPER_VERSION" in
    *version=3.54.1*) ;;
    *) fail "helper SQLite version mismatch: $HELPER_VERSION" ;;
esac
case "$HELPER_VERSION" in
    *555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76*) ;;
    *) fail "helper SQLite source id mismatch: $HELPER_VERSION" ;;
esac

"$XSHT_BIN" check "$ROOT/dev/shm" > "$OUT/xsht_check.out" 2>&1 || {
    cat "$OUT/xsht_check.out" >&2
    fail "xsht check dev/shm failed"
}

rm -rf "$RUN" "$OUT/result"
mkdir -p "$RUN" "$OUT/result"

run_script() {
    name=$1
    script=$2
    set +e
    "$XSH_BIN" "$ROOT/dev/shm/$script" > "$OUT/$name.raw" 2> "$OUT/$name.err"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        first=$(head -n 1 "$OUT/$name.err" 2>/dev/null | tr '\t\r\n' '   ')
        printf 'RESULT\t%s\tfails\tscript_exit=%s %s\n' "$name" "$rc" "$first" > "$OUT/result/$name"
        SCRIPT_ERRORS=$((SCRIPT_ERRORS + 1))
        return 0
    fi
    awk -F '\t' '$1 == "RESULT" { print; exit }' "$OUT/$name.raw" > "$OUT/result/$name"
    if [ ! -s "$OUT/result/$name" ]; then
        printf 'RESULT\t%s\tfails\tmissing_result_line\n' "$name" > "$OUT/result/$name"
        SCRIPT_ERRORS=$((SCRIPT_ERRORS + 1))
    fi
}

SCRIPT_ERRORS=0
run_script 1 check1_reader.xsh
run_script 2 check2_writer.xsh
run_script 3 check3_marks.xsh
run_script 5 check5_growth.xsh
run_script control control.xsh
printf 'RESULT\t4\tfails\tordering_and_atomicity_not_documented_observed_only_see_README_section_4\n' > "$OUT/result/4"

result_status() {
    awk -F '\t' '$1 == "RESULT" { print $3; exit }' "$OUT/result/$1"
}
await_detail() {
    awk -F '\t' '$1 == "RESULT" { for (i = 4; i <= NF; i++) printf "%s%s", (i > 4 ? "\t" : ""), $i; print ""; exit }' "$OUT/result/$1" | tr '\t\r\n|' '   /'
}

HOST_SYS=$(uname -s)
HOST_MACHINE=$(uname -m)
HOST_RELEASE=$(uname -r)
case "$HOST_SYS-$HOST_MACHINE" in
    Darwin-arm64)
        HOST_LABEL="macOS arm64"
        OTHER_HOSTS="Linux amd64 musl; Linux arm64 musl"
        ;;
    Linux-x86_64)
        HOST_LABEL="Linux amd64 musl"
        OTHER_HOSTS="macOS arm64; Linux arm64 musl"
        ;;
    Linux-aarch64)
        HOST_LABEL="Linux arm64 musl"
        OTHER_HOSTS="macOS arm64; Linux amd64 musl"
        ;;
    *)
        HOST_LABEL="$HOST_SYS $HOST_MACHINE"
        OTHER_HOSTS="macOS arm64; Linux amd64 musl; Linux arm64 musl"
        ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || echo unknown)

echo "Host: $HOST_LABEL ($HOST_SYS $HOST_RELEASE $HOST_MACHINE), pagesize=$PAGE_SIZE"
echo "SQLite: 3.54.1 source_id=2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76 sqlite3.c_sha256=$SQLITE_C_SHA"
echo "Tools: $XSH_VERSION; $XSHT_VERSION"
echo ""
echo "| Check | $HOST_LABEL | Detail |"
echo "|---|---|---|"
printf '| 1 mapped writer, positioned reader | %s | %s |\n' "$(result_status 1)" "$(await_detail 1)"
printf '| 2 positioned writer, mapped reader | %s | %s |\n' "$(result_status 2)" "$(await_detail 2)"
printf '| 3 read marks, checkpoint both ways | %s | %s |\n' "$(result_status 3)" "$(await_detail 3)"
printf '| 4 ordering and atomicity | %s | %s |\n' "$(result_status 4)" "$(await_detail 4)"
printf '| 5 growth and truncation | %s | %s |\n' "$(result_status 5)" "$(await_detail 5)"
printf '| control injected violation | %s | %s |\n' "$(result_status control)" "$(await_detail control)"
echo ""
echo "Other hosts: $OTHER_HOSTS: not run"
echo ""

CONTROL_STATUS=$(result_status control)
if [ "$SCRIPT_ERRORS" -ne 0 ]; then
    fail "$SCRIPT_ERRORS check script(s) failed to run"
fi
if [ "$CONTROL_STATUS" != "holds" ]; then
    fail "control did not detect an injected violation"
fi
exit 0
