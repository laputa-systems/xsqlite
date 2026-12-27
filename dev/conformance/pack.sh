#!/bin/sh
# Runs SQL packs from tests/packs. "reference" proves the pack with SQLite; "native" runs the engine; "both" does both.
set -eu

[ "$#" -ge 2 ] || { echo "usage: pack.sh reference|native|both PACK..." >&2; exit 2; }
MODE=$1
shift
case "$MODE" in reference) DRIVERS=oracle ;; native) DRIVERS=native ;; both) DRIVERS="oracle native" ;; *) echo "pack: unknown mode $MODE" >&2; exit 2 ;; esac
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
OUT=.work/conformance/packs
mkdir -p "$OUT"
digest() {
    sum=$(PATH="$PATH:/sbin" sha256sum "$1") || return 1
    echo "${sum%% *}"
}
STATUS=0
FILE_TIMEOUT_MS=${PACK_FILE_TIMEOUT_MS:-900000}
for pack in "$@"; do
    file=tests/packs/$pack.test
    [ -f "$file" ] || { echo "pack: missing $file" >&2; exit 1; }
    statements=$(awk '/^statement / { n++ } END { print n + 0 }' "$file")
    queries=$(awk '/^query / { n++ } END { print n + 0 }' "$file")
    [ "$queries" -ge 25 ] || { echo "pack: $pack has $queries queries; at least 25 are required" >&2; exit 1; }
    if grep -n -E '^(skipif|onlyif|halt)' "$file" >&2; then echo "pack: $pack may not skip records" >&2; exit 1; fi
    digest_value=$(digest "$file")
    printf 'pack:%s\tpacks\t%s.test\t%s\t%s\t%s\tpack\t%s\trequired\tproject pack\n' "$pack" "$pack" "$digest_value" "$statements" "$queries" "$pack" > "$OUT/$pack.inventory.tsv"
    for driver in $DRIVERS; do
        .work/tools/xsh dev/conformance/run.xsh --driver "$driver" --memory --file-timeout-ms "$FILE_TIMEOUT_MS" --all --inventory "$OUT/$pack.inventory.tsv" --corpus tests/packs --out "$OUT/$pack.$driver.tsv" || STATUS=1
    done
done
exit "$STATUS"
