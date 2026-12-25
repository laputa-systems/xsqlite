#!/bin/sh
# Runs the engine over the smoke corpus and every pack. Writes id, passed records and total records to .work/conformance/score.tsv.
# A file that crashes or times out scores 0, so a partial run cannot raise or lower the score by chance.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
OUT=.work/conformance
mkdir -p "$OUT"
set --
while read -r id; do
    case "$id" in ''|'#'*) continue ;; esac
    set -- "$@" --select "$id"
done < conformance/smoke.txt
rm -f "$OUT/native.tsv"
.work/tools/xsh dev/conformance/run.xsh --driver native --memory --file-timeout-ms 120000 --out "$OUT/native.tsv" "$@" > "$OUT/native.log" 2>&1 || true
[ -s "$OUT/native.tsv" ] || { cat "$OUT/native.log" >&2; exit 1; }
REPORTS=$OUT/native.tsv
INVENTORIES=conformance/cases.tsv
for file in tests/packs/*.test; do
    [ -f "$file" ] || continue
    pack=$(basename "$file" .test)
    rm -f "$OUT/packs/$pack.native.tsv"
    sh dev/conformance/pack.sh native "$pack" >> "$OUT/native.log" 2>&1 || true
    [ -s "$OUT/packs/$pack.native.tsv" ] || { echo "score: no report for $pack" >&2; exit 1; }
    REPORTS="$REPORTS $OUT/packs/$pack.native.tsv"
    INVENTORIES="$INVENTORIES $OUT/packs/$pack.inventory.tsv"
done
# shellcheck disable=SC2086
cat $INVENTORIES > "$OUT/inventory.tsv"
# shellcheck disable=SC2086
cat $REPORTS > "$OUT/reports.tsv"
{
    printf '# id\tpassed\ttotal\n'
    awk 'BEGIN { FS = OFS = "\t" } /^#/ { next }
        FNR == NR { total[$1] = $5 + $6; next }
        $6 == "not-run" { next }
        { finished = ($6 == "pass" || $6 == "divergent" || $6 == "unsupported") && $7 > 0; print $1, (finished ? $9 : 0), (finished ? $7 : total[$1]) }' "$OUT/inventory.tsv" "$OUT/reports.tsv" | LC_ALL=C sort
} > "$OUT/score.tsv"
awk -F '\t' '!/^#/ { passed += $2; total += $3; files++; if ($2 == $3) whole++ } END { printf "score: %d of %d native records, %d of %d files whole; smoke corpus and packs only, not C6\n", passed, total, whole, files }' "$OUT/score.tsv"
