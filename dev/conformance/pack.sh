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
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
STATUS=0
for pack in "$@"; do
    file=tests/packs/$pack.test
    [ -f "$file" ] || { echo "pack: missing $file" >&2; exit 1; }
    statements=$(grep -c '^statement ' "$file" || true)
    queries=$(grep -c '^query ' "$file" || true)
    [ "$queries" -ge 25 ] || { echo "pack: $pack has $queries queries; at least 25 are required" >&2; exit 1; }
    if grep -n -E '^(skipif|onlyif|halt)' "$file" >&2; then echo "pack: $pack may not skip records" >&2; exit 1; fi
    printf 'pack:%s\tpacks\t%s.test\t%s\t%s\t%s\tpack\t%s\trequired\tproject pack\n' "$pack" "$pack" "$(digest "$file")" "$statements" "$queries" "$pack" > "$OUT/$pack.inventory.tsv"
    for driver in $DRIVERS; do
        .work/tools/xsh dev/conformance/run.xsh --driver "$driver" --memory --all --inventory "$OUT/$pack.inventory.tsv" --corpus tests/packs --out "$OUT/$pack.$driver.tsv" || STATUS=1
    done
done
exit "$STATUS"
