#!/bin/sh
# Measures one qualification host inside a prepared checkout tree and writes
# one receipt TSV: fresh make checks, packs, full 622-file corpus, crash
# campaigns, strict replays and freeze. Every check appends its status and
# exact counts; the receipt records the commit measured and the durability
# profile. The unsafe non-durable profile is excluded and recorded as such.
set -u

HOST=${1:?usage: measure.sh HOST RECEIPT}
RECEIPT=${2:?usage: measure.sh HOST RECEIPT}
COMMIT=${COMMIT:?measure.sh needs COMMIT in the environment}
CAP_MS=${CAP_MS:-900000}
PACK_JOBS=${PACK_JOBS:-4}
CORPUS_LIMIT=${CORPUS_LIMIT:-}
EMULATED=${EMULATED:-no}
IMAGE=${IMAGE:--}
CR_SEEDS=${CR_SEEDS:-}
WC_SEEDS=${WC_SEEDS:-}
LOGDIR=${LOGDIR:-.work/tmp/qualify-logs}

if [ -z "${JOBS:-}" ]; then
    case "$(uname -s)" in
        Darwin) JOBS=$(sysctl -n hw.ncpu 2>/dev/null || echo 4) ;;
        *) JOBS=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 4) ;;
    esac
fi
case "$JOBS" in
    ''|*[!0-9]*|0) JOBS=4 ;;
esac
case "$CAP_MS" in
    ''|*[!0-9]*|0) CAP_MS=900000 ;;
esac

mkdir -p "$LOGDIR" "$(dirname -- "$RECEIPT")"
TMPF="$LOGDIR/receipt.fields"
PROGRESS="$LOGDIR/progress.log"
: > "$TMPF"
: > "$PROGRESS"

progress() {
    printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >> "$PROGRESS"
    printf 'qualify: %s %s\n' "$HOST" "$*"
}

field() {
    printf '%s\t%s\n' "$1" "$2" >> "$TMPF"
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

int_or_zero() {
    case "${1:-}" in
        ''|*[!0-9]*) printf '0\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

line_kv() {
    awk -v prefix="$2" -v key="$3" '
        index($0, prefix) == 1 {
            for (i = 1; i <= NF; i++) {
                split($i, a, "=")
                if (a[1] == key) { print a[2]; exit }
            }
        }
    ' "$1"
}

XSH=.work/tools/xsh
XSHT=.work/tools/xsht

OS=$(uname -s)
ARCH=$(uname -m)
case "$OS" in
    Darwin)
        PLATFORM="darwin/$ARCH"
        LIBC="libSystem"
        DIST="macOS $(sw_vers -productVersion 2>/dev/null || echo unknown) ($(sw_vers -buildVersion 2>/dev/null || echo unknown))"
        ;;
    Linux)
        PLATFORM="linux/$ARCH"
        if [ -f /etc/alpine-release ]; then
            DIST="Alpine $(cat /etc/alpine-release)"
        else
            DIST=$(awk -F= '$1 == "PRETTY_NAME" { gsub(/"/, "", $2); print $2; exit }' /etc/os-release 2>/dev/null)
            [ -n "$DIST" ] || DIST="Linux"
        fi
        LIBC=$(ldd --version 2>&1 | head -n 2 | tr '\n' ' ' | awk '{ sub(/ $/, ""); print }')
        [ -n "$LIBC" ] || LIBC="unknown"
        ;;
    *)
        PLATFORM="$OS/$ARCH"
        LIBC="unknown"
        DIST="$OS"
        ;;
esac
if command -v cc >/dev/null 2>&1; then
    COMPILER=$(cc --version 2>&1 | head -n 1)
elif command -v gcc >/dev/null 2>&1; then
    COMPILER=$(gcc --version 2>&1 | head -n 1)
else
    COMPILER="unknown"
fi

field schema qualification-receipt/1
field commit "$COMMIT"
field host "$HOST"
field platform "$PLATFORM"
field arch "$ARCH"
field libc "$LIBC"
field kernel "$(uname -r)"
field distribution "$DIST"
field image "$IMAGE"
field emulated "$EMULATED"
if [ -x "$XSH" ]; then
    field xsh_sha256 "$(sha256_file "$XSH")"
    field xsh_version "$("$XSH" --version 2>&1 | head -n 1)"
else
    field xsh_sha256 "missing"
    field xsh_version "missing"
fi
if [ -x "$XSHT" ]; then
    field xsht_sha256 "$(sha256_file "$XSHT")"
    field xsht_version "$("$XSHT" --version 2>&1 | head -n 1)"
else
    field xsht_sha256 "missing"
    field xsht_version "missing"
fi
field compiler "$COMPILER"
field cap_ms "$CAP_MS"
field durability_profile durable
field excluded_profiles unsafe
field crash_profile durable
field wal_profile durable
if [ -z "$CORPUS_LIMIT" ]; then
    field corpus_scope full
    field corpus_limit "-"
else
    field corpus_scope bounded
    field corpus_limit "smallest_records:$CORPUS_LIMIT"
fi
field corpus_shards "$JOBS"

finish() {
    result=$(awk -F '\t' '
        $1 ~ /^check_/ {
            checks++
            split($2, w, " ")
            if (w[1] != "pass") bad = 1
        }
        END { print (checks > 0 && !bad) ? "pass" : "fail" }
    ' "$TMPF")
    awk -F '\t' '$1 != "result" { print }' "$TMPF" > "$TMPF.body"
    mv "$TMPF.body" "$TMPF"
    field result "$result"
    cp "$TMPF" "$RECEIPT.tmp.$$" && mv "$RECEIPT.tmp.$$" "$RECEIPT"
    progress "done result=$result receipt=$RECEIPT"
}

if [ ! -x "$XSH" ] || [ ! -x "$XSHT" ]; then
    progress "missing pinned tools"
    finish
    exit 0
fi

record_check() {
    name=$1
    status=$2
    started=$3
    now=$(date +%s)
    secs=$((now - started))
    field "check_$name" "$status $secs s"
    progress "check $name $status ${secs}s"
}

run_check() {
    name=$1
    shift
    log="$LOGDIR/$HOST-$name.log"
    start=$(date +%s)
    progress "start $name"
    st=0
    "$@" > "$log" 2>&1 || st=$?
    if [ "$st" -eq 0 ]; then
        record_check "$name" pass "$start"
    else
        record_check "$name" fail "$start"
    fi
}

run_check check make check
run_check pure make pure
run_check controls make controls
run_check interop make interop
run_check differential make differential
run_check conformance make conformance

measure_packs() {
    start=$(date +%s)
    log="$LOGDIR/$HOST-packs.log"
    progress "start packs"
    rm -rf .work/conformance/packs
    mkdir -p .work/conformance/packs
    st=0
    "$XSH" dev/conformance/manifest.xsh > "$LOGDIR/pack-manifest-all.tsv" 2> "$log" || st=$?
    if [ "$st" -ne 0 ] || [ ! -s "$LOGDIR/pack-manifest-all.tsv" ]; then
        field packs_total 0
        field packs_pass 0
        for cls in partial divergent unsupported limited timeout crashed missing; do
            field "packs_$cls" 0
        done
        field packs_records_passed 0
        field packs_records_total 0
        record_check packs fail "$start"
        return
    fi
    awk -F '\t' '$1 ~ /^pack:/' "$LOGDIR/pack-manifest-all.tsv" > "$LOGDIR/pack-manifest.tsv"
    packs=$(awk -F '\t' '{ sub(/^pack:/, "", $1); print $1 }' "$LOGDIR/pack-manifest.tsv")
    running=0
    for pack in $packs; do
        sh dev/conformance/pack.sh native "$pack" > ".work/conformance/packs/$pack.log" 2>&1 &
        running=$((running + 1))
        if [ "$running" -ge "$PACK_JOBS" ]; then
            wait
            running=0
        fi
    done
    wait
    : > "$LOGDIR/pack-reports.tsv"
    for pack in $packs; do
        part=".work/conformance/packs/$pack.native.tsv"
        if [ -f "$part" ]; then
            cat "$part" >> "$LOGDIR/pack-reports.tsv"
        fi
    done
    awk -f dev/conformance/account.awk "$LOGDIR/pack-manifest.tsv" "$LOGDIR/pack-reports.tsv" > "$LOGDIR/pack-score.tsv" 2> "$LOGDIR/pack-account.log" || true
    awk -F '\t' -v out="$TMPF" '
        BEGIN {
            split("pass partial divergent unsupported limited timeout crashed missing", names, " ")
            for (i in names) cls[names[i]] = 0
        }
        $0 !~ /^#/ {
            n++
            cls[$4]++
            passed += $2
            total += $3
            name = $1
            sub(/^pack:/, "", name)
            printf "pack_%s\t%s %s/%s\n", name, $4, $2, $3 >> out
        }
        END {
            printf "packs_total\t%d\n", n >> out
            printf "packs_pass\t%d\n", cls["pass"] >> out
            printf "packs_partial\t%d\n", cls["partial"] >> out
            printf "packs_divergent\t%d\n", cls["divergent"] >> out
            printf "packs_unsupported\t%d\n", cls["unsupported"] >> out
            printf "packs_limited\t%d\n", cls["limited"] >> out
            printf "packs_timeout\t%d\n", cls["timeout"] >> out
            printf "packs_crashed\t%d\n", cls["crashed"] >> out
            printf "packs_missing\t%d\n", cls["missing"] >> out
            printf "packs_records_passed\t%d\n", passed >> out
            printf "packs_records_total\t%d\n", total >> out
        }
    ' "$LOGDIR/pack-score.tsv"
    st=0
    awk -F '\t' '
        $0 !~ /^#/ {
            n++
            if ($4 == "pass" && $2 == $3 && $3 > 0) ok++
            p += $2
            t += $3
        }
        END { exit !(n == 22 && ok == 22 && p == t && t > 0) }
    ' "$LOGDIR/pack-score.tsv" || st=$?
    if [ "$st" -eq 0 ]; then
        record_check packs pass "$start"
    else
        record_check packs fail "$start"
    fi
}

measure_corpus() {
    start=$(date +%s)
    base="$LOGDIR/corpus"
    rm -rf "$base"
    mkdir -p "$base/parts" "$base/logs" "$base/ids"
    progress "start corpus cap_ms=$CAP_MS shards=$JOBS"
    if [ -s dev/qualify/full-manifest.tsv ]; then
        cp dev/qualify/full-manifest.tsv "$base/manifest.tsv"
    else
        st=0
        "$XSH" dev/qualify/full_manifest.xsh > "$base/manifest.tsv" 2> "$base/manifest.log" || st=$?
        if [ "$st" -ne 0 ] || [ ! -s "$base/manifest.tsv" ]; then
            : > "$base/manifest.tsv"
        fi
    fi
    if [ -n "$CORPUS_LIMIT" ]; then
        case "$CORPUS_LIMIT" in
            ''|*[!0-9]*|0)
                progress "invalid corpus limit $CORPUS_LIMIT"
                : > "$base/manifest.tsv"
                ;;
        esac
        awk -F '\t' -v limit="$CORPUS_LIMIT" '
            { total[NR] = $2 + 0; id[NR] = $1 }
            END {
                n = NR
                for (i = 1; i <= n; i++) idx[i] = i
                for (i = 1; i <= n; i++) {
                    for (j = i + 1; j <= n; j++) {
                        if (total[idx[j]] < total[idx[i]] || (total[idx[j]] == total[idx[i]] && id[idx[j]] < id[idx[i]])) {
                            t = idx[i]; idx[i] = idx[j]; idx[j] = t
                        }
                    }
                }
                for (i = 1; i <= n && i <= limit; i++) print id[idx[i]] "\t" total[idx[i]]
            }
        ' "$base/manifest.tsv" > "$base/run-manifest.tsv"
        progress "bounded corpus selected files=$(awk 'END { print NR + 0 }' "$base/run-manifest.tsv")"
    else
        cp "$base/manifest.tsv" "$base/run-manifest.tsv"
    fi
    awk -F '\t' -v jobs="$JOBS" -v out="$base" '
        { id[NR] = $1; total[NR] = $2 + 0 }
        END {
            n = NR
            for (i = 1; i <= n; i++) idx[i] = i
            for (i = 1; i <= n; i++) {
                for (j = i + 1; j <= n; j++) {
                    if (total[idx[j]] > total[idx[i]]) {
                        t = idx[i]; idx[i] = idx[j]; idx[j] = t
                    }
                }
            }
            for (s = 0; s < jobs; s++) load[s] = 0
            for (i = 1; i <= n; i++) {
                best = 0
                for (s = 1; s < jobs; s++) {
                    if (load[s] < load[best]) best = s
                }
                print id[idx[i]] >> (out "/ids/shard-" best ".ids")
                load[best] += total[idx[i]]
            }
        }
    ' "$base/run-manifest.tsv"
    pids=""
    shard_count=0
    mkdir -p "$base/done"
    for ids in "$base"/ids/shard-*.ids; do
        [ -s "$ids" ] || continue
        shard=$(basename "$ids" .ids)
        shard_count=$((shard_count + 1))
        (
            set --
            while IFS= read -r id; do
                set -- "$@" --select "$id"
            done < "$ids"
            .work/tools/xsh dev/conformance/run.xsh --driver native --memory --file-timeout-ms "$CAP_MS" --out "$base/parts/$shard.tsv" "$@" > "$base/logs/$shard.log" 2>&1
            st=$?
            : > "$base/done/$shard.done"
            exit "$st"
        ) &
        pids="$pids $!"
    done
    while :; do
        done_count=$(ls "$base/done" 2>/dev/null | wc -l | tr -d ' ')
        rows=$(cat "$base"/parts/*.tsv 2>/dev/null | grep -c '^slt:' || true)
        printf '%s corpus progress rows=%s done_shards=%s/%s\n' "$(date -u +%H:%M:%SZ)" "$rows" "$done_count" "$shard_count" >> "$PROGRESS"
        [ "$done_count" -ge "$shard_count" ] && break
        sleep 60
    done
    wait
    : > "$base/reports.tsv"
    for part in "$base"/parts/*.tsv; do
        [ -f "$part" ] || continue
        awk -F '\t' '$0 !~ /^#/ && NF >= 12' "$part" >> "$base/reports.tsv"
    done
    awk -f dev/conformance/account.awk "$base/manifest.tsv" "$base/reports.tsv" > "$base/score.tsv" 2> "$base/account.log" || true
    # Frozen zero-record exception: slt:index/view/10/slt_good_0 is the empty file
    # in the pinned sqllogictest corpus (sha256 of no bytes) and the pinned oracle
    # baseline also reports it unsupported with no applicable records. It keeps its
    # place in the fixed 622-file denominator and is accounted explicitly; every
    # other unexecuted or nonpassing required case still fails the corpus check.
    frozen_id=slt:index/view/10/slt_good_0
    frozen_sha=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
    zero_verified=no
    if [ "$(awk -F '\t' -v id="$frozen_id" '$0 !~ /^#/ && $1 == id { print $2; exit }' "$base/manifest.tsv")" = "0" ] \
        && [ -f .work/src/sqllogictest/test/index/view/10/slt_good_0.test ] \
        && [ "$(sha256_file .work/src/sqllogictest/test/index/view/10/slt_good_0.test)" = "$frozen_sha" ] \
        && [ "$(awk -F '\t' -v id="$frozen_id" '$0 !~ /^#/ && $1 == id && $3 + 0 == 0 { print 1; exit }' "$base/score.tsv")" = "1" ] \
        && awk -F '\t' -v id="$frozen_id" '$0 !~ /^#/ && $1 == id && $6 == "unsupported" { ok = 1 } END { exit !ok }' conformance/reference-baseline.tsv; then
        zero_verified=yes
    fi
    awk -F '\t' -v out="$TMPF" -v frozen="$frozen_id" -v zero="$zero_verified" '
        BEGIN {
            split("pass partial divergent unsupported limited timeout crashed missing", names, " ")
            for (i in names) cls[names[i]] = 0
            zero_record = 0
        }
        $0 !~ /^#/ {
            n++
            if (zero == "yes" && $1 == frozen && $3 + 0 == 0) { zero_record = 1; next }
            cls[$4]++
            passed += $2
            total += $3
        }
        END {
            printf "corpus_files\t%d\n", n >> out
            printf "corpus_pass\t%d\n", cls["pass"] >> out
            printf "corpus_partial\t%d\n", cls["partial"] >> out
            printf "corpus_divergent\t%d\n", cls["divergent"] >> out
            printf "corpus_unsupported\t%d\n", cls["unsupported"] >> out
            printf "corpus_limited\t%d\n", cls["limited"] >> out
            printf "corpus_timeout\t%d\n", cls["timeout"] >> out
            printf "corpus_crashed\t%d\n", cls["crashed"] >> out
            printf "corpus_missing\t%d\n", cls["missing"] >> out
            printf "corpus_zero_record\t%d\n", zero_record >> out
            printf "corpus_zero_record_id\t%s\n", frozen >> out
            printf "corpus_zero_record_sha256\t%s\n", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" >> out
            printf "corpus_zero_record_verified\t%s\n", zero >> out
            printf "corpus_records_passed\t%d\n", passed >> out
            printf "corpus_records_total\t%d\n", total >> out
        }
    ' "$base/score.tsv"
    awk -F '\t' -v frozen="$frozen_id" -v zero="$zero_verified" '$0 !~ /^#/ && $4 != "pass" && !(zero == "yes" && $1 == frozen && $3 + 0 == 0)' "$base/score.tsv" > "$base/debt.tsv" || true
    st=0
    awk -F '\t' -v frozen="$frozen_id" -v zero="$zero_verified" '
        BEGIN { zero_record = 0 }
        $0 !~ /^#/ {
            n++
            if (zero == "yes" && $1 == frozen && $3 + 0 == 0) { zero_record = 1; next }
            if ($4 == "pass") ok++
            p += $2
            t += $3
        }
        END { exit !(n == 622 && ok == 621 && zero_record == 1 && p == t && t > 0) }
    ' "$base/score.tsv" || st=$?
    if [ "$st" -eq 0 ]; then
        record_check corpus pass "$start"
    else
        record_check corpus fail "$start"
    fi
    pass_n=$(awk -F '\t' '$0 !~ /^#/ && $4 == "pass" { n++ } END { print n + 0 }' "$base/score.tsv")
    progress "done corpus pass=$pass_n shards=$JOBS"
}

measure_crash() {
    start=$(date +%s)
    log="$LOGDIR/$HOST-crash_campaign.log"
    progress "start crash_campaign profile=durable"
    st=0
    CR_SEEDS="$CR_SEEDS" "$XSH" tests/fault/campaign.xsh > "$log" 2>&1 || st=$?
    seeds=$(int_or_zero "$(line_kv "$log" "model_campaign " "seeds")")
    trials=$(int_or_zero "$(line_kv "$log" "model_campaign " "trials")")
    comparisons=$(int_or_zero "$(line_kv "$log" "model_campaign " "comparisons")")
    negative=$(int_or_zero "$(line_kv "$log" "model_campaign " "negative_controls")")
    mismatches=$(int_or_zero "$(line_kv "$log" "model_campaign " "mismatches")")
    field crash_seeds "$seeds"
    field crash_trials "$trials"
    field crash_comparisons "$comparisons"
    field crash_negative_controls "$negative"
    field crash_profile durable
    ok=$(awk -v s="$seeds" -v t="$trials" -v c="$comparisons" -v n="$negative" -v m="$mismatches" \
        'BEGIN { print (s > 0 && t > 0 && c > 0 && n > 0 && m == 0) ? 1 : 0 }')
    if [ "$st" -eq 0 ] && grep -q '^model_campaign ' "$log" && grep -q '^crash campaign ok ' "$log" && [ "$ok" = 1 ]; then
        record_check crash_campaign pass "$start"
    else
        record_check crash_campaign fail "$start"
    fi
}

measure_wal_crash() {
    start=$(date +%s)
    log="$LOGDIR/$HOST-wal_campaign.log"
    progress "start wal_campaign profile=durable"
    st=0
    WC_SEEDS="$WC_SEEDS" "$XSH" tests/fault/wal_campaign.xsh > "$log" 2>&1 || st=$?
    seeds=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "seeds")")
    trials=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "trials")")
    commit_trials=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "commit_trials")")
    checkpoint_trials=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "checkpoint_trials")")
    recovery_trials=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "recovery_trials")")
    comparisons=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "comparisons")")
    negative=$(int_or_zero "$(line_kv "$log" "wal_model_campaign " "negative_controls")")
    field wal_seeds "$seeds"
    field wal_trials "$trials"
    field wal_commit_trials "$commit_trials"
    field wal_checkpoint_trials "$checkpoint_trials"
    field wal_recovery_trials "$recovery_trials"
    field wal_comparisons "$comparisons"
    field wal_negative_controls "$negative"
    field wal_profile durable
    ok=$(awk -v s="$seeds" -v t="$trials" -v ct="$commit_trials" -v pt="$checkpoint_trials" -v rt="$recovery_trials" -v c="$comparisons" -v n="$negative" \
        'BEGIN { print (s > 0 && t > 0 && ct > 0 && pt > 0 && rt > 0 && c > 0 && n > 0) ? 1 : 0 }')
    if [ "$st" -eq 0 ] && grep -q '^wal_model_campaign ' "$log" && grep -q '^wal crash campaign ok ' "$log" && [ "$ok" = 1 ]; then
        record_check wal_campaign pass "$start"
    else
        record_check wal_campaign fail "$start"
    fi
}

measure_replays() {
    start=$(date +%s)
    log="$LOGDIR/$HOST-replays.log"
    progress "start replays strict"
    st=0
    "$XSH" dev/replay/run.xsh --strict > "$log" 2>&1 || st=$?
    scripts=$(int_or_zero "$(line_kv "$log" "replay: " "scripts")")
    passed=$(int_or_zero "$(line_kv "$log" "replay: " "pass")")
    divergent=$(int_or_zero "$(line_kv "$log" "replay: " "divergent")")
    unsupported=$(int_or_zero "$(line_kv "$log" "replay: " "unsupported")")
    crashed=$(int_or_zero "$(line_kv "$log" "replay: " "crashed")")
    comparisons=$(int_or_zero "$(line_kv "$log" "replay: " "comparisons")")
    missing=$(int_or_zero "$(line_kv "$log" "replay: " "missing")")
    field replays_scripts "$scripts"
    field replays_pass "$passed"
    field replays_divergent "$divergent"
    field replays_unsupported "$unsupported"
    field replays_crashed "$crashed"
    field replays_missing "$missing"
    field replays_comparisons "$comparisons"
    ok=$(awk -v s="$scripts" -v p="$passed" -v d="$divergent" -v u="$unsupported" -v c="$crashed" -v m="$missing" -v cmp="$comparisons" \
        'BEGIN { print (s > 0 && p == s && d == 0 && u == 0 && c == 0 && m == 0 && cmp > 0) ? 1 : 0 }')
    if [ "$st" -eq 0 ] && grep -q '^replay strict: PASS' "$log" && [ "$ok" = 1 ]; then
        record_check replays pass "$start"
    else
        record_check replays fail "$start"
    fi
}

measure_freeze() {
    start=$(date +%s)
    log="$LOGDIR/$HOST-freeze.log"
    progress "start freeze"
    st=0
    "$XSH" conformance/freeze.xsh > "$log" 2>&1 || st=$?
    cases=$(int_or_zero "$(line_kv "$log" "freeze: cases" "cases")")
    required=$(int_or_zero "$(line_kv "$log" "freeze: cases" "required")")
    features=$(int_or_zero "$(line_kv "$log" "freeze: features" "features")")
    covered=$(int_or_zero "$(line_kv "$log" "freeze: scope " "covered")")
    blockers=$(int_or_zero "$(line_kv "$log" "freeze: scope " "blockers")")
    packs=$(int_or_zero "$(line_kv "$log" "freeze: suites" "packs")")
    field freeze_cases "$cases"
    field freeze_required_cases "$required"
    field freeze_features "$features"
    field freeze_packs "$packs"
    field freeze_covered "$covered"
    field freeze_blockers "$blockers"
    ok=$(awk -v c="$cases" -v f="$features" -v cov="$covered" -v b="$blockers" -v p="$packs" \
        'BEGIN { print (c == 622 && f == 392 && cov == 255 && b == 0 && p == 22) ? 1 : 0 }')
    if [ "$st" -eq 0 ] && [ "$ok" = 1 ]; then
        record_check freeze pass "$start"
    else
        record_check freeze fail "$start"
    fi
}

measure_packs
measure_crash
measure_wal_crash
measure_replays
measure_freeze
measure_corpus

finish
exit 0
