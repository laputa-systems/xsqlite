#!/bin/sh
# Functional proof for resumable qualification on a bounded corpus:
# (a) run -> kill mid-run -> resume yields the same score, fields, reports and
#     per-file receipt rows as a fresh uninterrupted run;
# (b) files completed before the interruption are reused without re-execution
#     (logged status=resumed, receipt mtime unchanged, no runner start line);
# (c) a key-mismatched or corrupt receipt row, or a changed execution config
#     (cap_ms), is re-run instead of merged.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
cd "$ROOT"
COMMIT=$(git -C "$ROOT" rev-parse --verify HEAD)
CORPUS_LIMIT=${RESUME_CHECK_LIMIT:-3}
CAP_MS=${RESUME_CHECK_CAP_MS:-120000}
JOBS=${RESUME_CHECK_JOBS:-1}
WORK="$ROOT/.work/tmp/qualify-resume-check"

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) HOST=macos-arm64 ;;
    Linux-x86_64) HOST=linux-amd64 ;;
    Linux-aarch64) HOST=linux-arm64 ;;
    *) HOST="$(uname -s | tr 'A-Z' 'a-z')-$(uname -m)" ;;
esac

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

sha256_stdin() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        shasum -a 256 | awk '{print $1}'
    fi
}

rows_hash() {
    ls "$1"/files/*.tsv 2>/dev/null | sort | while IFS= read -r f; do
        cat "$f"
    done | sha256_stdin
}

mtime() {
    if stat -c %Y "$1" >/dev/null 2>&1; then
        stat -c %Y "$1"
    else
        stat -f %m "$1"
    fi
}

run_corpus() {
    base=$1
    receipts=$2
    resume=$3
    cap=$4
    rm -rf "$base"
    mkdir -p "$base"
    st=0
    COMMIT="$COMMIT" LOGDIR="$base" PROGRESS="$base/progress.log" CAP_MS="$cap" JOBS="$JOBS" PACK_JOBS=1 \
        CORPUS_LIMIT="$CORPUS_LIMIT" QUALIFY_FILE_RECEIPTS="$receipts" QUALIFY_RESUME="$resume" \
        sh dev/qualify/corpus.sh "$HOST" "$base" > "$base/corpus.out" 2>&1 || st=$?
    return "$st"
}

same_run() {
    label=$1
    base=$2
    receipts=$3
    cmp -s "$base/score.tsv" "$WORK/fresh-base/score.tsv" || {
        printf 'resume-check: %s score differs from fresh:\n' "$label" >&2
        diff "$WORK/fresh-base/score.tsv" "$base/score.tsv" | head -10 >&2
        exit 1
    }
    cmp -s "$base/fields.tsv" "$WORK/fresh-base/fields.tsv" || {
        printf 'resume-check: %s fields differ from fresh\n' "$label" >&2
        diff "$WORK/fresh-base/fields.tsv" "$base/fields.tsv" | head -10 >&2
        exit 1
    }
    cmp -s "$base/reports.tsv" "$WORK/fresh-base/reports.tsv" || {
        printf 'resume-check: %s reports differ from fresh\n' "$label" >&2
        exit 1
    }
    if [ "$(rows_hash "$receipts")" != "$(rows_hash "$WORK/fresh-receipts")" ]; then
        printf 'resume-check: %s per-file receipts differ from fresh\n' "$label" >&2
        exit 1
    fi
}

rm -rf "$WORK"
mkdir -p "$WORK"

printf 'resume-check: fresh bounded run (limit=%s cap_ms=%s jobs=%s host=%s)\n' "$CORPUS_LIMIT" "$CAP_MS" "$JOBS" "$HOST"
fresh_st=0
run_corpus "$WORK/fresh-base" "$WORK/fresh-receipts" 0 "$CAP_MS" || fresh_st=$?
fresh_files=$(ls "$WORK/fresh-receipts/files"/*.tsv 2>/dev/null | wc -l | tr -d ' ')
fresh_count=$(awk -F '\t' '$0 !~ /^#/ && $4 != "missing" { n++ } END { print n + 0 }' "$WORK/fresh-base/score.tsv")
printf 'resume-check: fresh exit=%s files_executed=%s bound=%s receipt_rows=%s\n' "$fresh_st" "$fresh_count" "$CORPUS_LIMIT" "$fresh_files"
[ "$fresh_files" -eq "$CORPUS_LIMIT" ] || { printf 'resume-check: expected %s fresh receipts, got %s\n' "$CORPUS_LIMIT" "$fresh_files" >&2; exit 1; }

printf 'resume-check: interrupted run\n'
int_base="$WORK/int-base"
int_receipts="$WORK/int-receipts"
mkdir -p "$int_base"
COMMIT="$COMMIT" LOGDIR="$int_base" PROGRESS="$int_base/progress.log" CAP_MS="$CAP_MS" JOBS="$JOBS" PACK_JOBS=1 \
    CORPUS_LIMIT="$CORPUS_LIMIT" QUALIFY_FILE_RECEIPTS="$int_receipts" QUALIFY_RESUME=0 \
    sh dev/qualify/corpus.sh "$HOST" "$int_base" > "$int_base/corpus.out" 2>&1 &
int_pid=$!
tries=0
while [ "$tries" -lt 1200 ]; do
    if ! kill -0 "$int_pid" 2>/dev/null; then
        break
    fi
    done_n=$(ls "$int_receipts/files"/*.tsv 2>/dev/null | wc -l | tr -d ' ')
    if [ "$done_n" -ge 1 ] && [ "$done_n" -lt "$CORPUS_LIMIT" ]; then
        break
    fi
    sleep 0.1
    tries=$((tries + 1))
done
for f in "$int_base"/pids/shard-*.pid; do
    [ -f "$f" ] || continue
    kill -9 "$(cat "$f")" 2>/dev/null || true
done
for f in "$int_base"/pids/child-*.pid; do
    [ -f "$f" ] || continue
    kill -9 "$(cat "$f")" 2>/dev/null || true
done
kill -9 "$int_pid" 2>/dev/null || true
wait "$int_pid" 2>/dev/null || true
sleep 1
done_n=$(ls "$int_receipts/files"/*.tsv 2>/dev/null | wc -l | tr -d ' ')
if [ "$done_n" -lt 1 ] || [ "$done_n" -ge "$CORPUS_LIMIT" ]; then
    printf 'resume-check: interruption reached %s/%s completed files; need partial set\n' "$done_n" "$CORPUS_LIMIT" >&2
    exit 1
fi
printf 'resume-check: killed mid-run with %s/%s files complete\n' "$done_n" "$CORPUS_LIMIT"
: > "$WORK/int-before.txt"
for f in "$int_receipts"/files/*.tsv; do
    id=$(cut -f 1 "$f")
    printf '%s\t%s\t%s\n' "$id" "$(mtime "$f")" "$(basename "$f")" >> "$WORK/int-before.txt"
done

printf 'resume-check: resumed run\n'
int_st=0
run_corpus "$WORK/int-resume-base" "$int_receipts" 1 "$CAP_MS" || int_st=$?
same_run "resumed run" "$WORK/int-resume-base" "$int_receipts"
resumed_n=$(grep -c 'status=resumed' "$WORK/int-resume-base/run.log" || true)
run_n=$(cat "$WORK/int-resume-base"/logs/shard-*.log 2>/dev/null | grep -c ' status=run outcome=' || true)
if [ "$resumed_n" -ne "$done_n" ]; then
    printf 'resume-check: resumed %s files, expected %s\n' "$resumed_n" "$done_n" >&2
    exit 1
fi
if [ "$run_n" -ne $((CORPUS_LIMIT - done_n)) ]; then
    printf 'resume-check: ran %s files, expected %s\n' "$run_n" "$((CORPUS_LIMIT - done_n))" >&2
    exit 1
fi
while IFS="$(printf '\t')" read -r id mt name; do
    [ -n "$id" ] || continue
    grep -q "file $id status=resumed" "$WORK/int-resume-base/run.log" || {
        printf 'resume-check: completed file %s was not resumed\n' "$id" >&2
        exit 1
    }
    grep -q "file $id status=run" "$WORK/int-resume-base/run.log" && {
        printf 'resume-check: completed file %s was logged as re-run\n' "$id" >&2
        exit 1
    }
    if grep -q " start $id\$" "$WORK/int-resume-base"/logs/shard-*.log 2>/dev/null; then
        printf 'resume-check: completed file %s was started again by a shard\n' "$id" >&2
        exit 1
    fi
    if [ "$(mtime "$int_receipts/files/$name")" != "$mt" ]; then
        printf 'resume-check: resumed receipt %s was rewritten\n' "$name" >&2
        exit 1
    fi
done < "$WORK/int-before.txt"
if [ "$int_st" -ne "$fresh_st" ]; then
    printf 'resume-check: resumed exit %s != fresh exit %s\n' "$int_st" "$fresh_st" >&2
    exit 1
fi
printf 'resume-check: resumed=%s rerun=0 run=%s; score/fields/reports/receipts equal fresh\n' "$resumed_n" "$run_n"

printf 'resume-check: key mismatch and corrupt rows re-run\n'
cp -R "$WORK/fresh-receipts" "$WORK/row-receipts"
row_files=$(ls "$WORK/row-receipts"/files/*.tsv | sort)
corrupt_file=$(printf '%s\n' "$row_files" | awk 'NR == 1')
mismatch_file=$(printf '%s\n' "$row_files" | awk 'NR == 2')
corrupt_id=$(cut -f 1 "$corrupt_file")
mismatch_id=$(cut -f 1 "$mismatch_file")
cut -f 1-4 "$corrupt_file" > "$corrupt_file.cut" && mv "$corrupt_file.cut" "$corrupt_file"
awk -F '\t' 'BEGIN { OFS = "\t" } { $15 = "0000000000000000000000000000000000000000"; print }' "$mismatch_file" > "$mismatch_file.bad" && mv "$mismatch_file.bad" "$mismatch_file"
row_st=0
run_corpus "$WORK/row-resume-base" "$WORK/row-receipts" 1 "$CAP_MS" || row_st=$?
same_run "key-mismatched row resume" "$WORK/row-resume-base" "$WORK/row-receipts"
row_resumed=$(grep -c 'status=resumed' "$WORK/row-resume-base/run.log" || true)
row_rerun=$(grep -c 'status=rerun' "$WORK/row-resume-base/run.log" || true)
if [ "$row_resumed" -ne $((CORPUS_LIMIT - 2)) ] || [ "$row_rerun" -ne 2 ]; then
    printf 'resume-check: row mismatch resumed=%s rerun=%s (expected %s and 2)\n' "$row_resumed" "$row_rerun" "$((CORPUS_LIMIT - 2))" >&2
    exit 1
fi
grep -q "file $corrupt_id status=rerun reason=corrupt" "$WORK/row-resume-base/run.log" || {
    printf 'resume-check: corrupt row %s not classified corrupt\n' "$corrupt_id" >&2
    exit 1
}
grep -q "file $mismatch_id status=rerun reason=commit" "$WORK/row-resume-base/run.log" || {
    printf 'resume-check: mismatched row %s not classified commit mismatch\n' "$mismatch_id" >&2
    exit 1
}
printf 'resume-check: corrupt row (%s) and key-mismatched row (%s) re-run, %s rows resumed\n' "$corrupt_id" "$mismatch_id" "$row_resumed"

printf 'resume-check: execution config mismatch re-runs all\n'
cp -R "$WORK/fresh-receipts" "$WORK/cap-receipts"
cap_st=0
run_corpus "$WORK/cap-base" "$WORK/cap-receipts" 1 "$((CAP_MS + 1))" || cap_st=$?
cap_resumed=$(grep -c 'status=resumed' "$WORK/cap-base/run.log" || true)
cap_run=$(cat "$WORK/cap-base"/logs/shard-*.log 2>/dev/null | grep -c ' status=run outcome=' || true)
cmp -s "$WORK/cap-base/score.tsv" "$WORK/fresh-base/score.tsv" || {
    printf 'resume-check: cap-mismatch rerun score differs from fresh\n' >&2
    exit 1
}
if [ "$cap_resumed" -ne 0 ] || [ "$cap_run" -ne "$CORPUS_LIMIT" ]; then
    printf 'resume-check: cap mismatch resumed=%s run=%s (expected 0 and %s)\n' "$cap_resumed" "$cap_run" "$CORPUS_LIMIT" >&2
    exit 1
fi
printf 'resume-check: changed cap_ms re-ran all %s files (resumed=%s)\n' "$cap_run" "$cap_resumed"

printf 'resume-check: PASS (fresh == resumed; completed files reused; mismatched keys re-run)\n'
