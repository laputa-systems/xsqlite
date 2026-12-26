#!/bin/sh
# Runs the engine over the smoke corpus and every pack. Writes id, passed, total, class and executed to .work/conformance/score.tsv.
# Each smoke file runs in its own shard when it is large (at least SCORE_LARGE_RECORDS records); the small files share SCORE_SMALL_SHARDS shards. A file that crashes or times out scores 0, so a partial run cannot raise or lower the score by chance.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
OUT=.work/conformance
mkdir -p "$OUT"
LARGE=${SCORE_LARGE_RECORDS:-400}
SMALL_SHARDS=${SCORE_SMALL_SHARDS:-2}
FILE_TIMEOUT_MS=${SCORE_FILE_TIMEOUT_MS:-900000}
rm -f "$OUT"/smoke-*.ids "$OUT"/smoke-*.tsv "$OUT"/smoke-*.log "$OUT/native.tsv"
.work/tools/xsh dev/conformance/manifest.xsh > "$OUT/manifest.tsv"
awk -v out="$OUT" -v large="$LARGE" -v small="$SMALL_SHARDS" '
    NR == FNR { total[$1] = $2; next }
    /^[^#]/ && NF {
        if (total[$0] + 0 >= large) { safe = $0; gsub(/[^A-Za-z0-9_-]/, "_", safe); print $0 >> (out "/smoke-large-" safe ".ids") }
        else { name = "smoke-small-" ((n++) % small) ".ids"; print $0 >> (out "/" name) }
    }
' "$OUT/manifest.tsv" conformance/smoke.txt
for ids in "$OUT"/smoke-*.ids; do
    [ -s "$ids" ] || continue
    name=$(basename "$ids" .ids)
    (
        set --
        while read -r id; do set -- "$@" --select "$id"; done < "$ids"
        exec .work/tools/xsh dev/conformance/run.xsh --driver native --memory --file-timeout-ms "$FILE_TIMEOUT_MS" --out "$OUT/$name.tsv" "$@" > "$OUT/$name.log" 2>&1
    ) &
done
wait
cat "$OUT"/smoke-*.log > "$OUT/native.log" 2>/dev/null || true
: > "$OUT/native.tsv"
first=1
for ids in "$OUT"/smoke-*.ids; do
    [ -s "$ids" ] || continue
    name=$(basename "$ids" .ids)
    part="$OUT/$name.tsv"
    [ -s "$part" ] || { echo "score: no report for smoke shard $name" >&2; cat "$OUT/$name.log" >&2; exit 1; }
    while read -r id; do
        grep -qF "$id	" "$part" || { echo "score: smoke shard $name report lacks $id" >&2; cat "$OUT/$name.log" >&2; exit 1; }
    done < "$ids"
    if [ "$first" = 1 ]; then
        grep '^#' "$part" > "$OUT/native.tsv" || true
        first=0
    fi
    awk -F '\t' '$1 !~ /^#/ && $6 != "not-run"' "$part" >> "$OUT/native.tsv" || true
done
[ -s "$OUT/native.tsv" ] || { cat "$OUT/native.log" >&2; exit 1; }
REPORTS=$OUT/native.tsv
INVENTORIES=conformance/cases.tsv
PACK_JOBS=${SCORE_PACK_JOBS:-4}
mkdir -p "$OUT/packs"
rm -f "$OUT"/packs/*.native.tsv "$OUT"/packs/*.log
packs=""
for file in tests/packs/*.test; do
    [ -f "$file" ] || continue
    packs="$packs $(basename "$file" .test)"
done
running=0
for pack in $packs; do
    sh dev/conformance/pack.sh native "$pack" > "$OUT/packs/$pack.log" 2>&1 &
    running=$((running + 1))
    if [ "$running" -ge "$PACK_JOBS" ]; then wait; running=0; fi
done
wait
for pack in $packs; do
    cat "$OUT/packs/$pack.log" >> "$OUT/native.log" 2>/dev/null || true
    [ -s "$OUT/packs/$pack.native.tsv" ] || { echo "score: no report for $pack" >&2; exit 1; }
    REPORTS="$REPORTS $OUT/packs/$pack.native.tsv"
    INVENTORIES="$INVENTORIES $OUT/packs/$pack.inventory.tsv"
done
# shellcheck disable=SC2086
cat $INVENTORIES > "$OUT/inventory.tsv"
# shellcheck disable=SC2086
cat $REPORTS > "$OUT/reports.tsv"
awk -f dev/conformance/account.awk "$OUT/manifest.tsv" "$OUT/reports.tsv" > "$OUT/score.raw.tsv"
{
    head -n 1 "$OUT/score.raw.tsv"
    tail -n +2 "$OUT/score.raw.tsv" | LC_ALL=C sort
} > "$OUT/score.tsv"
awk -F '\t' '!/^#/ { passed += $2; total += $3; files++; if ($2 == $3) whole++; cls[$4]++ }
    END {
        classes = ""
        split("pass partial divergent unsupported limited timeout crashed missing", names, " ")
        for (i = 1; i <= 8; i++) { if (cls[names[i]] > 0) classes = classes (classes == "" ? "" : ", ") names[i] "=" cls[names[i]] }
        if (classes == "") classes = "none"
        pct = total > 0 ? passed * 100.0 / total : 0
        printf "score: %d of %d native records (%.1f%%), %d of %d files whole; classes: %s; smoke corpus and packs only, not C6\n", passed, total, pct, whole, files, classes
    }' "$OUT/score.tsv"
