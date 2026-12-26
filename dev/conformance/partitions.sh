#!/bin/sh
# Runs deterministic, independently replayable partitions of the large smoke files against the native engine. Each partition executes the statements before its record range to rebuild the database state, then evaluates only its slice with the same comparison rules as a full run. Results expose semantic failures hidden behind full-file timeouts; the full-file smoke score and qualification gate are unchanged.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
OUT=.work/conformance/partitions
JOBS=${PARTITION_JOBS:-4}
TIMEOUT_MS=${PARTITION_TIMEOUT_MS:-900000}
rm -rf "$OUT"
mkdir -p "$OUT"

.work/tools/xsh dev/conformance/partitions.xsh > "$OUT/manifest.generated.tsv"
if ! diff -u conformance/partitions.tsv "$OUT/manifest.generated.tsv" > "$OUT/manifest.diff" 2>&1; then
    echo "partitions: conformance/partitions.tsv does not match the generated manifest" >&2
    cat "$OUT/manifest.diff" >&2
    exit 1
fi

: > "$OUT/rows.tsv"
n=0
running=0
while IFS='	' read -r id partition start end prefix_statements total; do
    case "$id" in ''|'#'*) continue ;; esac
    n=$((n + 1))
    (
        .work/tools/xsh dev/conformance/run.xsh --driver native --memory --select "$id" --records "$start:$end" --prefix-statements --file-timeout-ms "$TIMEOUT_MS" --out "$OUT/part-$n.tsv" > "$OUT/part-$n.log" 2>&1 || true
    ) &
    running=$((running + 1))
    if [ "$running" -ge "$JOBS" ]; then
        wait
        running=0
    fi
done < conformance/partitions.tsv
wait

n=0
while IFS='	' read -r id partition start end prefix_statements total; do
    case "$id" in ''|'#'*) continue ;; esac
    n=$((n + 1))
    part="$OUT/part-$n.tsv"
    if [ ! -s "$part" ]; then
        printf '%s\t%s\t%s\t%s\tmissing\t0\t0\t0\t0\t0\t0\tno report\n' "$id" "$partition" "$start" "$end" >> "$OUT/rows.tsv"
        continue
    fi
    awk -F '\t' -v id="$id" -v partition="$partition" -v start="$start" -v end="$end" '
        $1 == id && $0 !~ /^#/ {
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", id, partition, start, end, $6, $7, $8, $9, $10, $11, $12, $13
            found = 1
        }
        END { if (!found) printf "%s\t%s\t%s\t%s\tmissing\t0\t0\t0\t0\t0\t0\tno row\n", id, partition, start, end }
    ' "$part" >> "$OUT/rows.tsv"
done < conformance/partitions.tsv

awk -F '\t' '
    FNR == NR { if ($0 !~ /^#/ && NF >= 6) total[$1] = $6 + 0; next }
    {
        id = $1
        cls[$1, $5]++
        executed[$1] += $6 + 0
        passed[$1] += $8 + 0
        if ($5 == "pass" || $5 == "partial") {
            if ($7 + 0 > 0) ok[$1, "skipped"] += $7 + 0
        }
        parts[$1]++
        ids[id] = 1
        if ($5 != "pass" && $5 != "partial" && detail_printed[id] == 0) {
            detail_printed[id] = 1
            print "partitions: first failing partition of " id " #" $2 " [" $3 ":" $4 "] outcome=" $5 " detail=" substr($12, 1, 240) > "/dev/stderr"
        }
    }
    END {
        for (id in ids) {
            whole = (passed[id] == total[id])
            classes = ""
            split("pass divergent unsupported limited timeout crashed missing partial", names, " ")
            for (i = 1; i <= 8; i++) if (cls[id, names[i]] > 0) classes = classes (classes == "" ? "" : ", ") names[i] "=" cls[id, names[i]]
            printf "partitions: %s %d of %d records passed (%s) in %d partitions; classes: %s\n", id, passed[id], total[id], (whole ? "whole" : "incomplete"), parts[id], classes
        }
    }
' conformance/partitions.tsv "$OUT/rows.tsv"
