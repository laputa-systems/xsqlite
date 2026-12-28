#!/bin/sh
# Measures the fixed sqllogictest corpus for one qualification host and
# persists atomic per-file receipts. Each completed corpus file is one line of
# 26 tab-separated fields written to RECEIPTS/files/<safe-id>.tsv via tmp +
# fsync + rename, so an interrupted run keeps every completed row and leaves
# the in-flight file absent. RECEIPTS/key.tsv holds the 5-tuple key:
# engine revision (commit), toolchain digest (pinned xsh/xsht digests, oracle
# adapter stamp and binary sha, image digest), corpus revision plus each file's
# sha256, host identity (host, platform, arch, libc, kernel, distribution,
# emulated) and execution configuration (driver, driver flags, cap_ms, shards,
# pack_jobs, file timeout semantics). A stored row is reused only when all of
# its key fields and the file's sha256 match exactly and QUALIFY_RESUME=1;
# mismatched, stale or corrupt rows are deleted and re-run, never merged.
#
# Usage: corpus.sh --identity HOST     print identity/key receipt fields
#        corpus.sh HOST BASE           measure corpus into BASE logs/accounting
set -u

TAB=$(printf '\t')

if [ "${1:-}" = "--identity" ]; then
    MODE=identity
elif [ "${1:-}" = "--check-receipt" ]; then
    MODE=check
else
    MODE=run
fi

case "$MODE" in
    identity) HOST=${2:?usage: corpus.sh --identity HOST} ;;
    run) HOST=${1:?usage: corpus.sh HOST BASE}; BASE=${2:?usage: corpus.sh HOST BASE} ;;
    check) HOST=unused ;;
esac
if [ "$MODE" = "identity" ] || [ "$MODE" = "run" ]; then
    COMMIT=${COMMIT:?corpus.sh needs COMMIT in the environment}
fi

CAP_MS=${CAP_MS:-900000}
PACK_JOBS=${PACK_JOBS:-4}
CORPUS_LIMIT=${CORPUS_LIMIT:-}
IMAGE=${IMAGE:--}
EMULATED=${EMULATED:-no}
LOGDIR=${LOGDIR:-.work/tmp/qualify-logs}
PROGRESS=${PROGRESS:-$LOGDIR/progress.log}
XSH=${XSH:-.work/tools/xsh}
XSHT=${XSHT:-.work/tools/xsht}
CORPUS_ROOT=${QUALIFY_CORPUS_ROOT:-.work/src/sqllogictest}
RESUME=${QUALIFY_RESUME:-0}
FROZEN_ZERO_RECORD_ID=slt:index/view/10/slt_good_0
FROZEN_ZERO_RECORD_SHA=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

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
case "$PACK_JOBS" in
    ''|*[!0-9]*|0) PACK_JOBS=4 ;;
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

one_line() {
    tr '\t\r\n' '   ' | awk '{ sub(/[ ]+$/, ""); printf "%s", $0 }'
}

pin() {
    awk -v section="[$1]" -v key="$2" '
        $0 == section { on = 1; next }
        /^\[/ { on = 0 }
        on && $1 == key { gsub(/"/, "", $3); print $3; exit }
    ' tools.toml 2>/dev/null
}

fsync_path() {
    [ -x "$XSH" ] || return 0
    "$XSH" dev/qualify/fsync.xsh "$1" >/dev/null 2>&1 || true
}

load_identity() {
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
    KERNEL=$(uname -r)
    LIBC=$(printf '%s' "$LIBC" | one_line)
    DIST=$(printf '%s' "$DIST" | one_line)
    if command -v cc >/dev/null 2>&1; then
        COMPILER=$(cc --version 2>&1 | head -n 1 | one_line)
    elif command -v gcc >/dev/null 2>&1; then
        COMPILER=$(gcc --version 2>&1 | head -n 1 | one_line)
    else
        COMPILER="unknown"
    fi
    if [ -x "$XSH" ]; then
        XSH_SHA=$(sha256_file "$XSH")
        XSH_VERSION=$("$XSH" --version 2>&1 | head -n 1 | one_line)
    else
        XSH_SHA=missing
        XSH_VERSION=missing
    fi
    if [ -x "$XSHT" ]; then
        XSHT_SHA=$(sha256_file "$XSHT")
        XSHT_VERSION=$("$XSHT" --version 2>&1 | head -n 1 | one_line)
    else
        XSHT_SHA=missing
        XSHT_VERSION=missing
    fi
    case "$PLATFORM" in
        darwin/arm64) TOOLS_TARGET=aarch64-apple-darwin ;;
        linux/x86_64|linux/amd64) TOOLS_TARGET=x86_64-linux-musl ;;
        linux/aarch64|linux/arm64) TOOLS_TARGET=aarch64-linux-musl ;;
        *) TOOLS_TARGET=unknown ;;
    esac
    XSH_PINNED_SHA=$(pin "targets.$TOOLS_TARGET" sha256)
    XSHT_PINNED_SHA=$(pin "xsht.$TOOLS_TARGET" sha256)
    [ -n "$XSH_PINNED_SHA" ] || XSH_PINNED_SHA=missing
    [ -n "$XSHT_PINNED_SHA" ] || XSHT_PINNED_SHA=missing
    if [ -f dev/oracle/adapter.c ] && [ -f dev/oracle/build.sh ]; then
        ADAPTER_STAMP=$(cat dev/oracle/adapter.c dev/oracle/build.sh | sha256_stdin)
    else
        ADAPTER_STAMP=missing
    fi
    if [ -f .work/oracle/adapter ]; then
        ADAPTER_SHA=$(sha256_file .work/oracle/adapter)
    else
        ADAPTER_SHA=missing
    fi
    if [ -f .work/oracle/receipt.json ]; then
        ORACLE_SOURCE_SHA=$(awk -F'"' '/"source_sha256"/ { print $4; exit }' .work/oracle/receipt.json)
        ORACLE_SOURCE_ID=$(awk -F'"' '/"source_id"/ { print $4; exit }' .work/oracle/receipt.json)
    else
        ORACLE_SOURCE_SHA=missing
        ORACLE_SOURCE_ID=missing
    fi
    [ -n "$ORACLE_SOURCE_SHA" ] || ORACLE_SOURCE_SHA=missing
    [ -n "$ORACLE_SOURCE_ID" ] || ORACLE_SOURCE_ID=missing
    if [ -f conformance/cases.tsv ]; then
        CORPUS_REVISION=$(awk -F '\t' '$1 !~ /^#/ && NF >= 4 { print $2; exit }' conformance/cases.tsv)
        CORPUS_CASES_SHA=$(sha256_file conformance/cases.tsv)
    else
        CORPUS_REVISION=missing
        CORPUS_CASES_SHA=missing
    fi
    [ -n "$CORPUS_REVISION" ] || CORPUS_REVISION=missing
    if [ -f dev/qualify/full-manifest.tsv ]; then
        CORPUS_MANIFEST_SHA=$(sha256_file dev/qualify/full-manifest.tsv)
    else
        CORPUS_MANIFEST_SHA=missing
    fi
    DRIVER=native
    DRIVER_FLAGS="--memory"
    FILE_TIMEOUT_SCOPE="per-file"
    TOOLCHAIN_DIGEST=$(
        {
            printf 'target=%s\n' "$TOOLS_TARGET"
            printf 'xsh_sha256=%s\n' "$XSH_SHA"
            printf 'xsht_sha256=%s\n' "$XSHT_SHA"
            printf 'xsh_pinned_sha256=%s\n' "$XSH_PINNED_SHA"
            printf 'xsht_pinned_sha256=%s\n' "$XSHT_PINNED_SHA"
            printf 'adapter_stamp=%s\n' "$ADAPTER_STAMP"
            printf 'adapter_sha256=%s\n' "$ADAPTER_SHA"
            printf 'oracle_source_sha256=%s\n' "$ORACLE_SOURCE_SHA"
            printf 'oracle_sqlite_source_id=%s\n' "$ORACLE_SOURCE_ID"
            printf 'image=%s\n' "$IMAGE"
        } | sha256_stdin
    )
    EXEC_DIGEST=$(
        {
            printf 'driver=%s\n' "$DRIVER"
            printf 'driver_flags=%s\n' "$DRIVER_FLAGS"
            printf 'cap_ms=%s\n' "$CAP_MS"
            printf 'file_timeout_ms=%s\n' "$CAP_MS"
            printf 'file_timeout_scope=%s\n' "$FILE_TIMEOUT_SCOPE"
            printf 'corpus_shards=%s\n' "$JOBS"
            printf 'pack_jobs=%s\n' "$PACK_JOBS"
        } | sha256_stdin
    )
    KEY_DIGEST=$(
        {
            printf 'engine_revision=%s\n' "$COMMIT"
            printf 'toolchain_digest=%s\n' "$TOOLCHAIN_DIGEST"
            printf 'corpus_revision=%s\n' "$CORPUS_REVISION"
            printf 'corpus_cases_sha256=%s\n' "$CORPUS_CASES_SHA"
            printf 'corpus_manifest_sha256=%s\n' "$CORPUS_MANIFEST_SHA"
            printf 'host=%s\n' "$HOST"
            printf 'platform=%s\n' "$PLATFORM"
            printf 'arch=%s\n' "$ARCH"
            printf 'libc=%s\n' "$LIBC"
            printf 'kernel=%s\n' "$KERNEL"
            printf 'distribution=%s\n' "$DIST"
            printf 'emulated=%s\n' "$EMULATED"
            printf 'exec_config_digest=%s\n' "$EXEC_DIGEST"
        } | sha256_stdin
    )
}

emit_identity() {
    printf 'commit\t%s\n' "$COMMIT"
    printf 'host\t%s\n' "$HOST"
    printf 'platform\t%s\n' "$PLATFORM"
    printf 'arch\t%s\n' "$ARCH"
    printf 'libc\t%s\n' "$LIBC"
    printf 'kernel\t%s\n' "$KERNEL"
    printf 'distribution\t%s\n' "$DIST"
    printf 'image\t%s\n' "$IMAGE"
    printf 'emulated\t%s\n' "$EMULATED"
    printf 'xsh_sha256\t%s\n' "$XSH_SHA"
    printf 'xsh_version\t%s\n' "$XSH_VERSION"
    printf 'xsht_sha256\t%s\n' "$XSHT_SHA"
    printf 'xsht_version\t%s\n' "$XSHT_VERSION"
    printf 'compiler\t%s\n' "$COMPILER"
    printf 'cap_ms\t%s\n' "$CAP_MS"
    printf 'pack_jobs\t%s\n' "$PACK_JOBS"
    printf 'driver\t%s\n' "$DRIVER"
    printf 'driver_flags\t%s\n' "$DRIVER_FLAGS"
    printf 'file_timeout_ms\t%s\n' "$CAP_MS"
    printf 'file_timeout_scope\t%s\n' "$FILE_TIMEOUT_SCOPE"
    printf 'corpus_revision\t%s\n' "$CORPUS_REVISION"
    printf 'corpus_cases_sha256\t%s\n' "$CORPUS_CASES_SHA"
    printf 'corpus_manifest_sha256\t%s\n' "$CORPUS_MANIFEST_SHA"
    printf 'corpus_shards\t%s\n' "$JOBS"
    printf 'toolchain_target\t%s\n' "$TOOLS_TARGET"
    printf 'toolchain_xsh_pinned_sha256\t%s\n' "$XSH_PINNED_SHA"
    printf 'toolchain_xsht_pinned_sha256\t%s\n' "$XSHT_PINNED_SHA"
    printf 'toolchain_adapter_stamp\t%s\n' "$ADAPTER_STAMP"
    printf 'toolchain_adapter_sha256\t%s\n' "$ADAPTER_SHA"
    printf 'toolchain_oracle_source_sha256\t%s\n' "$ORACLE_SOURCE_SHA"
    printf 'toolchain_oracle_sqlite_source_id\t%s\n' "$ORACLE_SOURCE_ID"
    printf 'toolchain_digest\t%s\n' "$TOOLCHAIN_DIGEST"
    printf 'exec_config_digest\t%s\n' "$EXEC_DIGEST"
    printf 'key_digest\t%s\n' "$KEY_DIGEST"
}

emit_key() {
    printf 'schema\t%s\n' "qualification-file-key/1"
    printf 'file_receipt_schema\t%s\n' "qualification-file-receipt/1"
    printf 'commit\t%s\n' "$COMMIT"
    printf 'toolchain_digest\t%s\n' "$TOOLCHAIN_DIGEST"
    printf 'toolchain_target\t%s\n' "$TOOLS_TARGET"
    printf 'toolchain_xsh_sha256\t%s\n' "$XSH_SHA"
    printf 'toolchain_xsht_sha256\t%s\n' "$XSHT_SHA"
    printf 'toolchain_xsh_pinned_sha256\t%s\n' "$XSH_PINNED_SHA"
    printf 'toolchain_xsht_pinned_sha256\t%s\n' "$XSHT_PINNED_SHA"
    printf 'toolchain_adapter_stamp\t%s\n' "$ADAPTER_STAMP"
    printf 'toolchain_adapter_sha256\t%s\n' "$ADAPTER_SHA"
    printf 'toolchain_oracle_source_sha256\t%s\n' "$ORACLE_SOURCE_SHA"
    printf 'toolchain_oracle_sqlite_source_id\t%s\n' "$ORACLE_SOURCE_ID"
    printf 'toolchain_image\t%s\n' "$IMAGE"
    printf 'corpus_revision\t%s\n' "$CORPUS_REVISION"
    printf 'corpus_cases_sha256\t%s\n' "$CORPUS_CASES_SHA"
    printf 'corpus_manifest_sha256\t%s\n' "$CORPUS_MANIFEST_SHA"
    printf 'host\t%s\n' "$HOST"
    printf 'host_platform\t%s\n' "$PLATFORM"
    printf 'host_arch\t%s\n' "$ARCH"
    printf 'host_libc\t%s\n' "$LIBC"
    printf 'host_kernel\t%s\n' "$KERNEL"
    printf 'host_distribution\t%s\n' "$DIST"
    printf 'host_emulated\t%s\n' "$EMULATED"
    printf 'exec_config_digest\t%s\n' "$EXEC_DIGEST"
    printf 'exec_cap_ms\t%s\n' "$CAP_MS"
    printf 'exec_corpus_shards\t%s\n' "$JOBS"
    printf 'exec_pack_jobs\t%s\n' "$PACK_JOBS"
    printf 'exec_driver\t%s\n' "$DRIVER"
    printf 'exec_driver_flags\t%s\n' "$DRIVER_FLAGS"
    printf 'exec_file_timeout_ms\t%s\n' "$CAP_MS"
    printf 'exec_file_timeout_scope\t%s\n' "$FILE_TIMEOUT_SCOPE"
    printf 'key_digest\t%s\n' "$KEY_DIGEST"
}

load_identity
if [ "$MODE" = "identity" ]; then
    emit_identity
    exit 0
fi

progress() {
    mkdir -p "$(dirname -- "$PROGRESS")"
    printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >> "$PROGRESS"
    printf 'qualify: %s %s\n' "$HOST" "$*"
}

RECEIPTS_DIR=${QUALIFY_FILE_RECEIPTS:-$(dirname -- "$LOGDIR")/receipts/$HOST}
FILES_DIR="$RECEIPTS_DIR/files"
mkdir -p "$BASE" "$RECEIPTS_DIR" "$FILES_DIR" "$BASE/parts" "$BASE/logs" "$BASE/runner" "$BASE/ids" "$BASE/pids" "$BASE/done"

# Validate a stored receipt row against the current 5-tuple and this file's
# manifest total, pinned corpus sha256 and inventory metadata. Prints "ok" or
# the first mismatch reason; corrupt/stale rows are re-run, never merged.
receipt_check() {
    f=$1
    rid=$2
    rtotal=$3
    rpath=$4
    rsha=$5
    rdisp=$6
    runit=$7
    rcap=$8
    awk -F '\t' \
        -v rid="$rid" -v rtotal="$rtotal" -v rpath="$rpath" -v rsha="$rsha" \
        -v rdisp="$rdisp" -v runit="$runit" -v rcap="$rcap" \
        -v commit="$COMMIT" -v toolchain="$TOOLCHAIN_DIGEST" -v corpus="$CORPUS_REVISION" \
        -v host="$HOST" -v arch="$ARCH" -v emulated="$EMULATED" \
        -v capms="$CAP_MS" -v shards="$JOBS" -v packjobs="$PACK_JOBS" \
        -v execd="$EXEC_DIGEST" -v keyd="$KEY_DIGEST" '
        BEGIN { lines = 0; reason = "" }
        {
            lines++
            if (lines > 1) {
                if (reason == "") { reason = "corrupt" }
                next
            }
            if (NF != 26) { reason = "corrupt"; next }
            if ($1 != rid) { reason = "id"; next }
            if ($2 != rpath) { reason = "path"; next }
            if ($3 != rdisp) { reason = "disposition"; next }
            if ($4 != runit) { reason = "unit"; next }
            if ($5 != rcap) { reason = "capability"; next }
            if ($6 !~ /^(pass|divergent|unsupported|limited|timeout|crashed)$/) { reason = "outcome"; next }
            if ($7 !~ /^[0-9]+$/ || $8 !~ /^[0-9]+$/ || $9 !~ /^[0-9]+$/ || $10 !~ /^[0-9]+$/ || $11 !~ /^[0-9]+$/ || $12 !~ /^[0-9]+$/) {
                reason = "corrupt"; next
            }
            if ($14 !~ /^[0-9]+$/ || $22 !~ /^[0-9]+$/ || $23 !~ /^[0-9]+$/ || $24 !~ /^[0-9]+$/) {
                reason = "corrupt"; next
            }
            if ($6 == "pass" && $7 + 0 <= 0) { reason = "corrupt"; next }
            if ($14 + 0 != rtotal + 0) { reason = "total"; next }
            if ($18 != rsha) { reason = "sha"; next }
            if ($15 != commit) { reason = "commit"; next }
            if ($16 != toolchain) { reason = "toolchain"; next }
            if ($17 != corpus) { reason = "corpus"; next }
            if ($19 != host) { reason = "host"; next }
            if ($20 != arch) { reason = "arch"; next }
            if ($21 != emulated) { reason = "emulated"; next }
            if ($22 != capms) { reason = "cap_ms"; next }
            if ($23 != shards) { reason = "shards"; next }
            if ($24 != packjobs) { reason = "pack_jobs"; next }
            if ($25 != execd) { reason = "exec_config"; next }
            if ($26 != keyd) { reason = "key_digest"; next }
        }
        END {
            if (reason == "") { reason = (lines == 1 ? "ok" : "corrupt") }
            print reason
        }
    ' "$f"
}

receipt_key_check() {
    f=$1
    awk -F '\t' \
        -v commit="$COMMIT" -v toolchain="$TOOLCHAIN_DIGEST" -v corpus="$CORPUS_REVISION" \
        -v host="$HOST" -v arch="$ARCH" -v emulated="$EMULATED" \
        -v capms="$CAP_MS" -v shards="$JOBS" -v packjobs="$PACK_JOBS" \
        -v execd="$EXEC_DIGEST" -v keyd="$KEY_DIGEST" '
        BEGIN { lines = 0; reason = "" }
        {
            lines++
            if (lines > 1) {
                if (reason == "") { reason = "corrupt" }
                next
            }
            if (NF != 26) { reason = "corrupt"; next }
            if ($6 !~ /^(pass|divergent|unsupported|limited|timeout|crashed)$/) { reason = "outcome"; next }
            if ($7 !~ /^[0-9]+$/ || $8 !~ /^[0-9]+$/ || $9 !~ /^[0-9]+$/ || $10 !~ /^[0-9]+$/ || $11 !~ /^[0-9]+$/ || $12 !~ /^[0-9]+$/) {
                reason = "corrupt"; next
            }
            if ($14 !~ /^[0-9]+$/ || $22 !~ /^[0-9]+$/ || $23 !~ /^[0-9]+$/ || $24 !~ /^[0-9]+$/) {
                reason = "corrupt"; next
            }
            if ($15 != commit) { reason = "commit"; next }
            if ($16 != toolchain) { reason = "toolchain"; next }
            if ($17 != corpus) { reason = "corpus"; next }
            if ($19 != host) { reason = "host"; next }
            if ($20 != arch) { reason = "arch"; next }
            if ($21 != emulated) { reason = "emulated"; next }
            if ($22 != capms) { reason = "cap_ms"; next }
            if ($23 != shards) { reason = "shards"; next }
            if ($24 != packjobs) { reason = "pack_jobs"; next }
            if ($25 != execd) { reason = "exec_config"; next }
            if ($26 != keyd) { reason = "key_digest"; next }
        }
        END {
            if (reason == "") { reason = (lines == 1 ? "ok" : "corrupt") }
            print reason
        }
    ' "$f"
}

# Publish the 5-tuple key header for this host receipts dir atomically.
keytmp="$RECEIPTS_DIR/.key.tsv.tmp.$$"
emit_key > "$keytmp"
fsync_path "$keytmp"
mv "$keytmp" "$RECEIPTS_DIR/key.tsv"
fsync_path "$RECEIPTS_DIR"
emit_identity > "$BASE/identity.tsv"

# Fixed full denominator manifest and optional bounded run manifest.
if [ -s dev/qualify/full-manifest.tsv ]; then
    cp dev/qualify/full-manifest.tsv "$BASE/manifest.tsv"
else
    st=0
    "$XSH" dev/qualify/full_manifest.xsh > "$BASE/manifest.tsv" 2> "$BASE/manifest.log" || st=$?
    if [ "$st" -ne 0 ] || [ ! -s "$BASE/manifest.tsv" ]; then
        : > "$BASE/manifest.tsv"
    fi
fi
if [ -n "$CORPUS_LIMIT" ]; then
    case "$CORPUS_LIMIT" in
        *[!0-9]*|0)
            progress "invalid corpus limit $CORPUS_LIMIT"
            : > "$BASE/manifest.tsv"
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
    ' "$BASE/manifest.tsv" > "$BASE/run-manifest.tsv"
    progress "bounded corpus selected files=$(awk 'END { print NR + 0 }' "$BASE/run-manifest.tsv")"
else
    cp "$BASE/manifest.tsv" "$BASE/run-manifest.tsv"
fi

# Join the run manifest with the pinned inventory (path, sha256, disposition,
# unit, capability) and the sanitized receipt filename.
: > "$BASE/planned.tsv"
if [ -s "$BASE/run-manifest.tsv" ] && [ -f conformance/cases.tsv ]; then
    awk -F '\t' -v out="$BASE/planned.tsv" '
        FNR == NR {
            if ($0 ~ /^#/ || NF < 10) next
            cpath[$1] = $3; csha[$1] = $4; cunit[$1] = $7; ccap[$1] = $8; cdisp[$1] = $9
            next
        }
        $0 !~ /^#/ && NF >= 2 {
            id = $1; total = $2 + 0
            safe = id; gsub(/:/, "_", safe); gsub(/\//, "_", safe)
            if (!(id in csha)) { missing++; next }
            printf "%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\n", id, total, cpath[id], csha[id], cdisp[id], cunit[id], ccap[id], safe >> out
        }
        END { if (missing) exit 3 }
    ' conformance/cases.tsv "$BASE/run-manifest.tsv" || true
fi
if [ ! -s "$BASE/run-manifest.tsv" ]; then
    : > "$BASE/planned.tsv"
fi

# Remove stray tmp files and stale-key receipts that are not in this run's
# planned set, then decide for each planned file: resume or run.
: > "$BASE/run.log"
: > "$BASE/resumed.tsv"
: > "$BASE/remaining.tsv"
for t in "$FILES_DIR"/*.tmp.* "$FILES_DIR"/.*.tmp.*; do
    [ -f "$t" ] || continue
    rm -f "$t"
done

resumed_n=0
run_n=0
rerun_n=0
while IFS="$TAB" read -r id total path sha disp unit cap safe; do
    [ -n "$id" ] || continue
    receipt="$FILES_DIR/$safe.tsv"
    status=run
    reason=""
    if [ -f "$receipt" ]; then
        reason=$(receipt_check "$receipt" "$id" "$total" "$path" "$sha" "$disp" "$unit" "$cap")
        if [ "$reason" = "ok" ]; then
            if [ -f "$CORPUS_ROOT/$path" ]; then
                current_sha=$(sha256_file "$CORPUS_ROOT/$path")
            else
                current_sha=missing
            fi
            if [ "$current_sha" != "$sha" ]; then
                reason="corpus-current-sha"
            fi
        fi
        if [ "$reason" = "ok" ]; then
            if [ "$RESUME" = "1" ]; then
                status=resumed
            else
                status=run
            fi
        else
            rm -f "$receipt"
            status=rerun
            rerun_n=$((rerun_n + 1))
        fi
    fi
    case "$status" in
        resumed)
            head -n 1 "$receipt" | cut -f 1-13 >> "$BASE/resumed.tsv"
            printf 'file %s status=resumed\n' "$id" >> "$BASE/run.log"
            resumed_n=$((resumed_n + 1))
            ;;
        rerun)
            printf 'file %s status=rerun reason=%s\n' "$id" "$reason" >> "$BASE/run.log"
            printf '%s\t%s\n' "$id" "$total" >> "$BASE/remaining.tsv"
            run_n=$((run_n + 1))
            ;;
        *)
            printf '%s\t%s\n' "$id" "$total" >> "$BASE/remaining.tsv"
            run_n=$((run_n + 1))
            ;;
    esac
done < "$BASE/planned.tsv"

# Validate and clean receipts that are not part of this run's planned set.
if ls "$FILES_DIR"/*.tsv >/dev/null 2>&1; then
    ls "$FILES_DIR" | awk '
        /\.tsv$/ {
            name = $0
            sub(/\.tsv$/, "", name)
            print name
        }
    ' > "$BASE/have.txt"
    awk -F '\t' '
        NR == FNR { plan[$8] = 1; next }
        !($0 in plan) { print }
    ' "$BASE/planned.tsv" "$BASE/have.txt" > "$BASE/extra.txt"
    while IFS= read -r safe; do
        [ -n "$safe" ] || continue
        f="$FILES_DIR/$safe.tsv"
        reason=$(receipt_key_check "$f")
        if [ "$reason" != "ok" ]; then
            rm -f "$f"
            printf 'file %s status=pruned reason=%s\n' "$safe" "$reason" >> "$BASE/run.log"
        fi
    done < "$BASE/extra.txt"
fi
fsync_path "$FILES_DIR"

progress "corpus resume=$RESUME planned=$(awk 'END { print NR + 0 }' "$BASE/planned.tsv") resumed=$resumed_n run=$run_n rerun=$rerun_n"

# Shard the remaining files by descending record total, load-balanced.
awk -F '\t' -v jobs="$JOBS" -v out="$BASE" '
    BEGIN {
        while ((getline planline < (out "/planned.tsv")) > 0) {
            split(planline, p, "\t")
            plan[p[1]] = planline
        }
        nrem = 0
    }
    $0 !~ /^#/ && NF >= 2 && ($1 in plan) {
        nrem++
        prow[nrem] = plan[$1]
        total[nrem] = $2 + 0
    }
    END {
        for (i = 1; i <= nrem; i++) idx[i] = i
        for (i = 1; i <= nrem; i++) {
            for (j = i + 1; j <= nrem; j++) {
                if (total[idx[j]] > total[idx[i]]) {
                    t = idx[i]; idx[i] = idx[j]; idx[j] = t
                }
            }
        }
        for (s = 0; s < jobs; s++) load[s] = 0
        for (i = 1; i <= nrem; i++) {
            best = 0
            for (s = 1; s < jobs; s++) {
                if (load[s] < load[best]) best = s
            }
            print prow[idx[i]] >> (out "/ids/shard-" best ".plan")
            load[best] += total[idx[i]]
        }
    }
' "$BASE/remaining.tsv"

run_shard() {
    shard=$1
    plan="$2"
    log="$BASE/logs/shard-$shard.log"
    part="$BASE/parts/shard-$shard.tsv"
    : > "$log"
    : > "$part"
    worker_pid=$(sh -c 'echo $PPID')
    printf '%s\n' "$worker_pid" > "$BASE/pids/shard-$shard.pid"
    while IFS="$TAB" read -r id total path sha disp unit cap safe; do
        [ -n "$id" ] || continue
        outfile="$BASE/runner/$shard.$safe.tsv"
        rm -f "$outfile"
        printf '%s start %s\n' "$(date -u +%H:%M:%SZ)" "$id" >> "$log"
        "$XSH" dev/conformance/run.xsh --driver native --memory --file-timeout-ms "$CAP_MS" --out "$outfile" --select "$id" >> "$log" 2>&1 &
        child=$!
        printf '%s\n' "$child" > "$BASE/pids/child-$shard.pid"
        wait "$child"
        st=$?
        rm -f "$BASE/pids/child-$shard.pid"
        row=""
        if [ -f "$outfile" ]; then
            row=$(awk -F '\t' -v id="$id" '$1 == id && NF >= 13 { print; exit }' "$outfile")
        fi
        if [ -z "$row" ]; then
            printf '%s file %s status=no-report exit=%s\n' "$(date -u +%H:%M:%SZ)" "$id" "$st" >> "$log"
            continue
        fi
        oldifs=$IFS
        IFS="$TAB"
        set -f
        set -- $row
        set +f
        IFS=$oldifs
        rid=$1
        outcome=$6
        executed=$7
        skipped=$8
        passed=$9
        unsupported=${10}
        divergent=${11}
        limited=${12}
        detail=${13:-}
        if [ "$rid" != "$id" ]; then
            printf '%s file %s status=malformed reason=id\n' "$(date -u +%H:%M:%SZ)" "$id" >> "$log"
            continue
        fi
        case "$outcome" in
            pass|divergent|unsupported|limited|timeout|crashed) ;;
            *)
                printf '%s file %s status=malformed reason=outcome\n' "$(date -u +%H:%M:%SZ)" "$id" >> "$log"
                continue
                ;;
        esac
        bad=0
        for v in "$executed" "$skipped" "$passed" "$unsupported" "$divergent" "$limited"; do
            case "$v" in
                ''|*[!0-9]*) bad=1 ;;
            esac
        done
        if [ "$bad" -ne 0 ]; then
            printf '%s file %s status=malformed reason=counts\n' "$(date -u +%H:%M:%SZ)" "$id" >> "$log"
            continue
        fi
        if [ -f "$CORPUS_ROOT/$path" ]; then
            actual_sha=$(sha256_file "$CORPUS_ROOT/$path")
        else
            actual_sha=missing
        fi
        sha_state=match
        [ "$actual_sha" = "$sha" ] || sha_state=mismatch
        safe_detail=$(printf '%s' "$detail" | LC_ALL=C tr '\t\r\n' '   ' | LC_ALL=C tr -cd '\40-\176' | LC_ALL=C cut -c 1-200)
        [ -n "$safe_detail" ] || safe_detail="-"
        tmp="$FILES_DIR/.$safe.tsv.tmp.$shard.$$"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$id" "$path" "$disp" "$unit" "$cap" "$outcome" "$executed" "$skipped" "$passed" "$unsupported" "$divergent" "$limited" "$safe_detail" "$total" \
            "$COMMIT" "$TOOLCHAIN_DIGEST" "$CORPUS_REVISION" "$actual_sha" "$HOST" "$ARCH" "$EMULATED" "$CAP_MS" "$JOBS" "$PACK_JOBS" "$EXEC_DIGEST" "$KEY_DIGEST" > "$tmp"
        fsync_path "$tmp"
        mv "$tmp" "$FILES_DIR/$safe.tsv"
        fsync_path "$FILES_DIR"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$id" "$path" "$disp" "$unit" "$cap" "$outcome" "$executed" "$skipped" "$passed" "$unsupported" "$divergent" "$limited" "$safe_detail" >> "$part"
        printf '%s file %s status=run outcome=%s passed=%s total=%s sha=%s\n' "$(date -u +%H:%M:%SZ)" "$id" "$outcome" "$passed" "$total" "$sha_state" >> "$log"
    done < "$plan"
    printf '%s\n' ok > "$BASE/done/shard-$shard.done"
}

pids=""
shard_count=0
for plan in "$BASE"/ids/shard-*.plan; do
    [ -s "$plan" ] || continue
    shard=$(basename "$plan" .plan)
    shard=${shard#shard-}
    shard_count=$((shard_count + 1))
    rm -f "$BASE/done/shard-$shard.done"
    ( run_shard "$shard" "$plan" ) &
    pids="$pids $!"
done

if [ "$shard_count" -eq 0 ]; then
    touch "$BASE/done/shard-none.done"
fi
last_progress=0
while :; do
    done_count=$(ls "$BASE/done" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$shard_count" -eq 0 ]; then
        done_count=0
    fi
    rows=$(cat "$BASE"/parts/*.tsv "$BASE/resumed.tsv" 2>/dev/null | grep -c '^slt:' || true)
    now=$(date +%s)
    if [ "$shard_count" -eq 0 ] || [ "$done_count" -ge "$shard_count" ] || [ $((now - last_progress)) -ge 60 ]; then
        printf '%s corpus progress rows=%s done_shards=%s/%s resumed=%s\n' "$(date -u +%H:%M:%SZ)" "$rows" "$done_count" "$shard_count" "$resumed_n" >> "$PROGRESS"
        last_progress=$now
    fi
    [ "$shard_count" -eq 0 ] && break
    [ "$done_count" -ge "$shard_count" ] && break
    sleep 5
done
wait

# Clear any leftover pid markers.
rm -f "$BASE"/pids/*.pid

# Assemble the accounting report from resumed rows and completed rows, in
# fixed manifest order so a resumed run matches a fresh run byte for byte.
touch "$BASE/parts/empty.tsv"
: > "$BASE/reports.tsv"
awk -F '\t' -v manifest="$BASE/manifest.tsv" '
    BEGIN {
        while ((getline l < manifest) > 0) {
            if (l ~ /^#/) continue
            split(l, a, "\t")
            n++
            order[a[1]] = n
            ids[n] = a[1]
        }
    }
    $0 !~ /^#/ && NF >= 12 {
        id = $1
        if (id in order) rows[id] = $0
    }
    END {
        for (i = 1; i <= n; i++) {
            if (ids[i] in rows) print rows[ids[i]]
        }
    }
' "$BASE/resumed.tsv" "$BASE"/parts/*.tsv > "$BASE/reports.tsv"

awk -f dev/conformance/account.awk "$BASE/manifest.tsv" "$BASE/reports.tsv" > "$BASE/score.tsv" 2> "$BASE/account.log" || true

# Frozen zero-record exception: slt:index/view/10/slt_good_0 is the empty file
# in the pinned sqllogictest corpus (sha256 of no bytes) and the pinned oracle
# baseline also reports it unsupported with no applicable records. It keeps its
# place in the fixed 622-file denominator and is accounted explicitly; every
# other unexecuted or nonpassing required case still fails the corpus check.
frozen_id=$FROZEN_ZERO_RECORD_ID
frozen_sha=$FROZEN_ZERO_RECORD_SHA
zero_verified=no
if [ "$(awk -F '\t' -v id="$frozen_id" '$0 !~ /^#/ && $1 == id { print $2; exit }' "$BASE/manifest.tsv")" = "0" ] \
    && [ -f .work/src/sqllogictest/test/index/view/10/slt_good_0.test ] \
    && [ "$(sha256_file .work/src/sqllogictest/test/index/view/10/slt_good_0.test)" = "$frozen_sha" ] \
    && [ "$(awk -F '\t' -v id="$frozen_id" '$0 !~ /^#/ && $1 == id && $3 + 0 == 0 { print 1; exit }' "$BASE/score.tsv")" = "1" ] \
    && awk -F '\t' -v id="$frozen_id" '$0 !~ /^#/ && $1 == id && $6 == "unsupported" { ok = 1 } END { exit !ok }' conformance/reference-baseline.tsv; then
    zero_verified=yes
fi
receipts_n=$(ls "$FILES_DIR"/*.tsv 2>/dev/null | wc -l | tr -d ' ')
: > "$BASE/fields.tsv"
awk -F '\t' -v out="$BASE/fields.tsv" -v frozen="$frozen_id" -v zero="$zero_verified" -v receipts="$receipts_n" '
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
        printf "file_receipts\t%d\n", receipts >> out
    }
' "$BASE/score.tsv"
awk -F '\t' -v frozen="$frozen_id" -v zero="$zero_verified" '$0 !~ /^#/ && $4 != "pass" && !(zero == "yes" && $1 == frozen && $3 + 0 == 0)' "$BASE/score.tsv" > "$BASE/debt.tsv" || true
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
' "$BASE/score.tsv" || st=$?
pass_n=$(awk -F '\t' '$0 !~ /^#/ && $4 == "pass" { n++ } END { print n + 0 }' "$BASE/score.tsv")
sha_mismatch=$(cat "$BASE"/logs/shard-*.log 2>/dev/null | grep -c ' sha=mismatch$' || true)
if [ "$sha_mismatch" -gt 0 ]; then
    progress "corpus file sha256 mismatch count=$sha_mismatch"
    st=1
fi
if [ "$st" -eq 0 ]; then
    progress "done corpus pass=$pass_n shards=$JOBS resumed=$resumed_n"
else
    progress "done corpus fail pass=$pass_n shards=$JOBS resumed=$resumed_n"
fi
exit "$st"
