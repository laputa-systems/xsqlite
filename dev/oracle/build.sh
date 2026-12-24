#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
CRATE_NAME=libsqlite3-sys
CRATE_VERSION=0.40.0
CRATE_SHA256=b06e69070b7e12262b0cd90832f0a7396f142a2b330181255562decf9f0c6215
SQLITE_VERSION_EXPECTED=3.54.1
SQLITE_SOURCE_ID_EXPECTED='2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76'
if [ "${XSH_BIN:-}" = "" ]; then
    TOOLS_DIR=$(CDPATH= cd -- "$ROOT/../../tools" && pwd)
    XSH_BIN="$TOOLS_DIR/xsh"
fi
CC_BIN=${CC:-cc}
OPT_FLAG=-O2

WORK="$ROOT/.work"
SRC_ROOT="$WORK/src"
CRATE_DIR="$SRC_ROOT/$CRATE_NAME-$CRATE_VERSION"
SQLITE_DIR="$CRATE_DIR/sqlite3"
ORACLE_DIR="$WORK/oracle"
TMP_DIR="$WORK/tmp"

fail() {
    echo "build.sh: $*" >&2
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

mkdir -p "$SRC_ROOT" "$ORACLE_DIR" "$TMP_DIR"

ARCHIVE=
ARCHIVE_COUNT=0
for candidate in "$HOME"/.cargo/registry/cache/index.crates.io-*/"$CRATE_NAME-$CRATE_VERSION.crate"; do
    if [ -f "$candidate" ]; then
        ARCHIVE=$candidate
        ARCHIVE_COUNT=$((ARCHIVE_COUNT + 1))
    fi
done
[ "$ARCHIVE_COUNT" -eq 1 ] || fail "expected exactly one cached crate archive, found $ARCHIVE_COUNT"

ARCHIVE_DIGEST=$(sha256_of "$ARCHIVE")
[ "$ARCHIVE_DIGEST" = "$CRATE_SHA256" ] || fail "crate archive digest mismatch: $ARCHIVE_DIGEST"

rm -rf "$CRATE_DIR"
tar -xzf "$ARCHIVE" -C "$SRC_ROOT"
[ -f "$SQLITE_DIR/sqlite3.c" ] || fail "missing extracted sqlite3.c"
[ -f "$SQLITE_DIR/sqlite3.h" ] || fail "missing extracted sqlite3.h"
[ -f "$SQLITE_DIR/bindgen_bundled_version.rs" ] || fail "missing extracted bindgen file"

SQLITE_C_DIGEST=$(sha256_of "$SQLITE_DIR/sqlite3.c")
SQLITE_H_DIGEST=$(sha256_of "$SQLITE_DIR/sqlite3.h")
ADAPTER_C_DIGEST=$(sha256_of "$ROOT/dev/oracle/adapter.c")

HEADER_VERSION=$(awk '/^#define SQLITE_VERSION / { gsub(/"/, "", $3); print $3; exit }' "$SQLITE_DIR/sqlite3.h")
HEADER_SOURCE=$(awk -F'"' '/^#define SQLITE_SOURCE_ID / { print $2; exit }' "$SQLITE_DIR/sqlite3.h")
[ "$HEADER_VERSION" = "$SQLITE_VERSION_EXPECTED" ] || fail "sqlite3.h version mismatch: $HEADER_VERSION"
[ "$HEADER_SOURCE" = "$SQLITE_SOURCE_ID_EXPECTED" ] || fail "sqlite3.h source id mismatch: $HEADER_SOURCE"
SOURCE_VERSION=$(awk '/^#define SQLITE_VERSION / { gsub(/"/, "", $3); print $3; exit }' "$SQLITE_DIR/sqlite3.c")
SOURCE_SOURCE=$(awk -F'"' '/^#define SQLITE_SOURCE_ID / { print $2; exit }' "$SQLITE_DIR/sqlite3.c")
[ "$SOURCE_VERSION" = "$SQLITE_VERSION_EXPECTED" ] || fail "sqlite3.c version mismatch: $SOURCE_VERSION"
[ "$SOURCE_SOURCE" = "$SQLITE_SOURCE_ID_EXPECTED" ] || fail "sqlite3.c source id mismatch: $SOURCE_SOURCE"

SQLITE_DEFINE_FLAGS="-DSQLITE_CORE -DSQLITE_DEFAULT_FOREIGN_KEYS=1 -DSQLITE_ENABLE_API_ARMOR -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_FTS3 -DSQLITE_ENABLE_FTS3_PARENTHESIS -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_JSON1 -DSQLITE_ENABLE_LOAD_EXTENSION=1 -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_STAT4 -DSQLITE_SOUNDEX -DSQLITE_THREADSAFE=1 -DSQLITE_USE_URI -DHAVE_USLEEP=1 -DHAVE_ISNAN -D_POSIX_THREAD_SAFE_FUNCTIONS -DHAVE_LOCALTIME_R"

SQLITE_FLAGS_FILE="$TMP_DIR/sqlite_flags.txt"
ADAPTER_FLAGS_FILE="$TMP_DIR/adapter_flags.txt"
LINK_FLAGS_FILE="$TMP_DIR/link_flags.txt"
: > "$SQLITE_FLAGS_FILE"
printf '%s\n' "$OPT_FLAG" '-w' >> "$SQLITE_FLAGS_FILE"
for flag in $SQLITE_DEFINE_FLAGS; do
    printf '%s\n' "$flag" >> "$SQLITE_FLAGS_FILE"
done
printf '%s\n' "$OPT_FLAG" '-Wall' '-Wextra' '-Werror' > "$ADAPTER_FLAGS_FILE"
if [ "$(uname -s)" = "Darwin" ]; then
    LINK_LIBS="-lm"
else
    LINK_LIBS="-lm -lpthread"
fi
: > "$LINK_FLAGS_FILE"
for flag in $LINK_LIBS; do
    printf '%s\n' "$flag" >> "$LINK_FLAGS_FILE"
done

"$CC_BIN" $OPT_FLAG -w $SQLITE_DEFINE_FLAGS -I "$SQLITE_DIR" -c "$SQLITE_DIR/sqlite3.c" -o "$ORACLE_DIR/sqlite3.o"
"$CC_BIN" $OPT_FLAG -Wall -Wextra -Werror -I "$SQLITE_DIR" -c "$ROOT/dev/oracle/adapter.c" -o "$ORACLE_DIR/adapter.o"
"$CC_BIN" $OPT_FLAG "$ORACLE_DIR/sqlite3.o" "$ORACLE_DIR/adapter.o" -o "$ORACLE_DIR/adapter" $LINK_LIBS
[ -x "$ORACLE_DIR/adapter" ] || fail "adapter binary not created"
COMPILER_VERSION=$("$CC_BIN" --version 2>&1 | head -n 1)

[ -x "$XSH_BIN" ] || fail "pinned xsh not executable: $XSH_BIN"
XSH_VERSION=$("$XSH_BIN" --version 2>&1 | head -n 1)
XSH_DIGEST=$(sha256_of "$XSH_BIN")

cat > "$TMP_DIR/compile_options.xsh" <<'XSH'
let db = sqlite.memory()?
let version_rows = db.query("select sqlite_version()")?.rows
for row in version_rows {
  let cell: Any = row[0]
  if cell is Str {
    print f"version:{cell}"
  }
}
let source_rows = db.query("select sqlite_source_id()")?.rows
for row in source_rows {
  let cell: Any = row[0]
  if cell is Str {
    print f"source:{cell}"
  }
}
let option_rows = db.query("pragma compile_options")?.rows
for row in option_rows {
  let cell: Any = row[0]
  if cell is Str {
    print f"option:{cell}"
  }
}
XSH
"$XSH_BIN" "$TMP_DIR/compile_options.xsh" > "$TMP_DIR/xsh_options.raw"

XSH_VERSION_REPORTED=$(awk 'index($0, "version:") == 1 { print substr($0, 9); exit }' "$TMP_DIR/xsh_options.raw")
XSH_SOURCE_REPORTED=$(awk 'index($0, "source:") == 1 { print substr($0, 8); exit }' "$TMP_DIR/xsh_options.raw")
[ "$XSH_VERSION_REPORTED" = "$SQLITE_VERSION_EXPECTED" ] || fail "pinned xsh SQLite version mismatch: $XSH_VERSION_REPORTED"
[ "$XSH_SOURCE_REPORTED" = "$SQLITE_SOURCE_ID_EXPECTED" ] || fail "pinned xsh SQLite source id mismatch: $XSH_SOURCE_REPORTED"

printf 'open\tc\t3a6d656d6f72793a\trwc\nexec\tc\t707261676d6120636f6d70696c655f6f7074696f6e73\nclose\tc\n' > "$TMP_DIR/adapter_options.in"
"$ORACLE_DIR/adapter" < "$TMP_DIR/adapter_options.in" > "$TMP_DIR/adapter_options.raw"

awk '$0 ~ /^option:/ { print substr($0, 8) }' "$TMP_DIR/xsh_options.raw" > "$TMP_DIR/xsh_options.unsorted"
awk -F '\t' '
function hexval(c) {
  return index("0123456789abcdef", c) - 1
}
function unhex(s,   i, high, low, out) {
  out = ""
  for (i = 1; i <= length(s); i += 2) {
    high = hexval(substr(s, i, 1))
    low = hexval(substr(s, i + 1, 1))
    if (high < 0 || low < 0) {
      exit 2
    }
    out = out sprintf("%c", high * 16 + low)
  }
  return out
}
$1 == "row" && NF == 2 && substr($2, 1, 1) == "t" {
  print unhex(substr($2, 2))
}
' "$TMP_DIR/adapter_options.raw" > "$TMP_DIR/adapter_options.unsorted"
LC_ALL=C sort "$TMP_DIR/xsh_options.unsorted" > "$TMP_DIR/xsh_options.txt"
LC_ALL=C sort "$TMP_DIR/adapter_options.unsorted" > "$TMP_DIR/adapter_options.txt"
[ -s "$TMP_DIR/xsh_options.txt" ] || fail "pinned xsh reported no compile options"
[ -s "$TMP_DIR/adapter_options.txt" ] || fail "adapter reported no compile options"

cat > "$TMP_DIR/compare_options.awk" <<'AWK'
function cause(opt, direction) {
  if (opt ~ /^COMPILER=/) {
    return "reported C compiler identity differs between the adapter build toolchain and the pinned xsh release toolchain"
  }
  if (direction == "adapter-only" && opt ~ /^ENABLE_/) {
    return "adapter build defines this feature through the build.rs flags; pinned xsh does not report it"
  }
  if (direction == "xsh-only" && opt ~ /^ENABLE_/) {
    return "pinned xsh reports this feature; adapter build.rs flags do not define it"
  }
  return "UNEXPLAINED"
}
BEGIN {
  while ((getline line < af) > 0) {
    if (line != "") {
      adapter[line] = 1
    }
  }
  close(af)
  while ((getline line < xf) > 0) {
    if (line != "") {
      xsh[line] = 1
    }
  }
  close(xf)
  bad = 0
  for (opt in adapter) {
    if (!(opt in xsh)) {
      c = cause(opt, "adapter-only")
      print "adapter-only\t" opt "\t" c
      if (c == "UNEXPLAINED") {
        bad = 1
      }
    }
  }
  for (opt in xsh) {
    if (!(opt in adapter)) {
      c = cause(opt, "xsh-only")
      print "xsh-only\t" opt "\t" c
      if (c == "UNEXPLAINED") {
        bad = 1
      }
    }
  }
  exit bad
}
AWK
OPTION_STATUS=0
LC_ALL=C awk -v af="$TMP_DIR/adapter_options.txt" -v xf="$TMP_DIR/xsh_options.txt" -f "$TMP_DIR/compare_options.awk" > "$TMP_DIR/option_differences.unsorted" || OPTION_STATUS=$?
LC_ALL=C sort "$TMP_DIR/option_differences.unsorted" > "$TMP_DIR/option_differences.tsv"

cat > "$TMP_DIR/write_pins.awk" <<'AWK'
function esc(s,   t) {
  t = s
  gsub(/\\/, "\\\\", t)
  gsub(/"/, "\\\"", t)
  gsub(/\t/, "\\t", t)
  gsub(/\r/, "\\r", t)
  return t
}
function array_string(path,   line, first, out) {
  out = "["
  first = 1
  while ((getline line < path) > 0) {
    if (line == "") {
      continue
    }
    if (!first) {
      out = out ", "
    }
    out = out "\"" esc(line) "\""
    first = 0
  }
  close(path)
  return out "]"
}
function differences_string(path,   line, fields, count, out) {
  out = "["
  count = 0
  while ((getline line < path) > 0) {
    if (line == "") {
      continue
    }
    split(line, fields, "\t")
    if (count > 0) {
      out = out ", "
    }
    out = out "{\"direction\": \"" esc(fields[1]) "\", \"option\": \"" esc(fields[2]) "\", \"cause\": \"" esc(fields[3]) "\"}"
    count++
  }
  close(path)
  return out "]"
}
BEGIN {
  print "{"
  print "  \"schema\": 1,"
  print "  \"crate\": {"
  print "    \"name\": \"" esc(crate_name) "\","
  print "    \"version\": \"" esc(crate_version) "\","
  print "    \"archive\": \"" esc(archive) "\","
  print "    \"archive_sha256\": \"" esc(archive_sha256) "\","
  print "    \"extracted_path\": \"" esc(extracted_path) "\","
  print "    \"sqlite3_c\": \"" esc(sqlite3_c) "\","
  print "    \"sqlite3_c_sha256\": \"" esc(sqlite3_c_sha256) "\","
  print "    \"sqlite3_h\": \"" esc(sqlite3_h) "\","
  print "    \"sqlite3_h_sha256\": \"" esc(sqlite3_h_sha256) "\""
  print "  },"
  print "  \"sqlite\": {"
  print "    \"version\": \"" esc(sqlite_version) "\","
  print "    \"source_id\": \"" esc(sqlite_source_id) "\""
  print "  },"
  print "  \"adapter\": {"
  print "    \"source\": \"dev/oracle/adapter.c\","
  print "    \"source_sha256\": \"" esc(adapter_sha256) "\","
  print "    \"binary\": \".work/oracle/adapter\","
  print "    \"compiler\": \"" esc(compiler) "\","
  print "    \"compiler_version\": \"" esc(compiler_version) "\","
  print "    \"sqlite_compile_flags\": " array_string(sqlite_flags_file) ","
  print "    \"adapter_compile_flags\": " array_string(adapter_flags_file) ","
  print "    \"adapter_include\": \"" esc(adapter_include) "\","
  print "    \"link_flags\": " array_string(link_flags_file)
  print "  },"
  print "  \"xsh\": {"
  print "    \"path\": \"" esc(xsh_path) "\","
  print "    \"version\": \"" esc(xsh_version) "\","
  print "    \"sha256\": \"" esc(xsh_sha256) "\","
  print "    \"reported_sqlite_version\": \"" esc(xsh_reported_version) "\","
  print "    \"reported_sqlite_source_id\": \"" esc(xsh_reported_source_id) "\""
  print "  },"
  print "  \"compile_options\": {"
  print "    \"adapter\": " array_string(adapter_options_file) ","
  print "    \"xsh\": " array_string(xsh_options_file) ","
  print "    \"differences\": " differences_string(differences_file)
  print "  }"
  print "}"
}
AWK
LC_ALL=C awk \
    -v crate_name="$CRATE_NAME" \
    -v crate_version="$CRATE_VERSION" \
    -v archive="$ARCHIVE" \
    -v archive_sha256="$ARCHIVE_DIGEST" \
    -v extracted_path=".work/src/$CRATE_NAME-$CRATE_VERSION" \
    -v sqlite3_c=".work/src/$CRATE_NAME-$CRATE_VERSION/sqlite3/sqlite3.c" \
    -v sqlite3_c_sha256="$SQLITE_C_DIGEST" \
    -v sqlite3_h=".work/src/$CRATE_NAME-$CRATE_VERSION/sqlite3/sqlite3.h" \
    -v sqlite3_h_sha256="$SQLITE_H_DIGEST" \
    -v sqlite_version="$HEADER_VERSION" \
    -v sqlite_source_id="$HEADER_SOURCE" \
    -v adapter_sha256="$ADAPTER_C_DIGEST" \
    -v compiler="$CC_BIN" \
    -v compiler_version="$COMPILER_VERSION" \
    -v sqlite_flags_file="$SQLITE_FLAGS_FILE" \
    -v adapter_flags_file="$ADAPTER_FLAGS_FILE" \
    -v link_flags_file="$LINK_FLAGS_FILE" \
    -v adapter_include=".work/src/$CRATE_NAME-$CRATE_VERSION/sqlite3" \
    -v xsh_path="$XSH_BIN" \
    -v xsh_version="$XSH_VERSION" \
    -v xsh_sha256="$XSH_DIGEST" \
    -v xsh_reported_version="$XSH_VERSION_REPORTED" \
    -v xsh_reported_source_id="$XSH_SOURCE_REPORTED" \
    -v adapter_options_file="$TMP_DIR/adapter_options.txt" \
    -v xsh_options_file="$TMP_DIR/xsh_options.txt" \
    -v differences_file="$TMP_DIR/option_differences.tsv" \
    -f "$TMP_DIR/write_pins.awk" > "$TMP_DIR/pins.json.generated"
mv "$TMP_DIR/pins.json.generated" "$ROOT/dev/oracle/pins.json"

[ "$OPTION_STATUS" -eq 0 ] || fail "unexplained compile option differences; see dev/oracle/pins.json"
echo "adapter built: .work/oracle/adapter"
echo "pins: dev/oracle/pins.json"
