#!/bin/sh
# Runs the C6 qualification gate: fresh measurements of the exact commit on
# macOS arm64 (this host), Linux amd64 musl and Linux arm64 musl (pinned Alpine
# container), one receipt per host in conformance/receipts/, a summary in
# conformance/qualification.tsv, then dev/qualify/gate.xsh. Exits 0 only when
# every host passed every required case; otherwise lists the unmet debt and
# exits nonzero. Historical ratchet scores are never read here.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
PRIMARY=$(dirname -- "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")
REVISION=${QUALIFY_REVISION:-HEAD}
COMMIT=$(git -C "$ROOT" rev-parse --verify "$REVISION^{commit}")
RECEIPT_DIR=${QUALIFY_RECEIPT_DIR:-$ROOT/conformance/receipts}
SUMMARY=${QUALIFY_SUMMARY:-$ROOT/conformance/qualification.tsv}
HOSTS=${QUALIFY_HOSTS:-"macos-arm64 linux-amd64 linux-arm64"}
CAP_MS=${QUALIFY_CAP_MS:-900000}
PACK_JOBS=${QUALIFY_PACK_JOBS:-4}
JOBS=${QUALIFY_JOBS:-}
CORPUS_LIMIT=${QUALIFY_CORPUS_LIMIT:-}
CR_SEEDS=${QUALIFY_CR_SEEDS:-}
WC_SEEDS=${QUALIFY_WC_SEEDS:-}
RESUME=${QUALIFY_RESUME:-0}
SCRATCH_ROOT=${QUALIFY_SCRATCH:-$PRIMARY/.work/tmp/qualify}
LINUX_BUILD_DIR=${QUALIFY_LINUX_BUILD:-$PRIMARY/.work/tmp/linux-build}

mkdir -p "$RECEIPT_DIR" "$SCRATCH_ROOT"

publish_file_receipts() {
    host=$1
    src=$2
    dst="$RECEIPT_DIR/$host"
    tmp="$RECEIPT_DIR/.$host.tmp.$$"
    rm -rf "$tmp"
    mkdir -p "$tmp/files"
    if [ -f "$src/key.tsv" ]; then
        cp "$src/key.tsv" "$tmp/key.tsv"
    fi
    if [ -d "$src/files" ]; then
        cp "$src"/files/*.tsv "$tmp/files/" 2>/dev/null || true
    fi
    rm -rf "$dst"
    mv "$tmp" "$dst"
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        PATH="$PATH:/sbin" sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

prepare_host_tree() {
    tree="$SCRATCH_ROOT/tree-$COMMIT"
    rm -rf "$tree"
    mkdir -p "$tree"
    git -C "$ROOT" archive "$COMMIT" | tar -x -C "$tree"
    git init -q "$tree"
    mkdir -p "$tree/.work/tmp"
    rm -rf "$tree/.work/tools" "$tree/.work/src" "$tree/.work/oracle"
    ln -s "$PRIMARY/.work/tools" "$tree/.work/tools"
    ln -s "$PRIMARY/.work/src" "$tree/.work/src"
    mkdir -p "$tree/.work/oracle"
    stamp=$(cat "$tree/dev/oracle/adapter.c" "$tree/dev/oracle/build.sh" | PATH="$PATH:/sbin" sha256sum | awk '{print $1}')
    oracle_cache="$SCRATCH_ROOT/oracle/$stamp"
    if [ -x "$oracle_cache/adapter" ]; then
        cp "$oracle_cache/adapter" "$tree/.work/oracle/adapter"
        if [ -f "$oracle_cache/receipt.json" ]; then
            cp "$oracle_cache/receipt.json" "$tree/.work/oracle/receipt.json"
        fi
        return 0
    fi
    usable=0
    if [ -x "$PRIMARY/.work/oracle/adapter" ] && [ -f "$PRIMARY/.work/oracle/receipt.json" ]; then
        want=$(awk -F'"' '/"source_sha256"/ { print $4; exit }' "$PRIMARY/.work/oracle/receipt.json")
        got=$(sha256_file "$tree/dev/oracle/adapter.c")
        if [ -n "$want" ] && [ "$want" = "$got" ]; then
            usable=1
        fi
    fi
    if [ "$usable" -eq 1 ]; then
        cp "$PRIMARY/.work/oracle/adapter" "$tree/.work/oracle/adapter"
        cp "$PRIMARY/.work/oracle/receipt.json" "$tree/.work/oracle/receipt.json"
    else
        if ! ( cd "$tree" && sh dev/setup.sh ) > "$SCRATCH_ROOT/host-setup.log" 2>&1; then
            printf 'qualify: host setup failed; see %s\n' "$SCRATCH_ROOT/host-setup.log" >&2
            return 1
        fi
    fi
    mkdir -p "$oracle_cache"
    cp "$tree/.work/oracle/adapter" "$oracle_cache/adapter"
    if [ -f "$tree/.work/oracle/receipt.json" ]; then
        cp "$tree/.work/oracle/receipt.json" "$oracle_cache/receipt.json"
    fi
    return 0
}

measure_macos() {
    host=macos-arm64
    receipt="$RECEIPT_DIR/$host.tsv"
    rm -f "$receipt"
    rm -rf "$RECEIPT_DIR/$host"
    if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
        printf 'qualify: %s requires a macOS arm64 host\n' "$host" >&2
        return 1
    fi
    prepare_host_tree || return 1
    tree="$SCRATCH_ROOT/tree-$COMMIT"
    logdir="$SCRATCH_ROOT/$COMMIT/$host"
    rm -rf "$logdir"
    mkdir -p "$logdir"
    printf 'qualify: measuring %s at %s (cap_ms=%s jobs=%s)\n' "$host" "$COMMIT" "$CAP_MS" "${JOBS:-auto}"
    st=0
    (
        cd "$tree"
        COMMIT="$COMMIT" EMULATED=no IMAGE="-" CAP_MS="$CAP_MS" JOBS="$JOBS" PACK_JOBS="$PACK_JOBS" \
            CORPUS_LIMIT="$CORPUS_LIMIT" CR_SEEDS="$CR_SEEDS" WC_SEEDS="$WC_SEEDS" LOGDIR="$logdir" \
            QUALIFY_RESUME="$RESUME" QUALIFY_FILE_RECEIPTS="$SCRATCH_ROOT/$COMMIT/receipts/$host" \
            sh dev/qualify/measure.sh "$host" "$receipt"
    ) > "$logdir/run.log" 2>&1 || st=$?
    publish_file_receipts "$host" "$SCRATCH_ROOT/$COMMIT/receipts/$host"
    if [ "$st" -ne 0 ]; then
        printf 'qualify: %s measurement failed (exit %s); log %s\n' "$host" "$st" "$logdir/run.log" >&2
    fi
    printf 'qualify: %s done; receipt %s; progress %s\n' "$host" "$receipt" "$logdir/progress.log"
}

measure_linux() {
    arch=$1
    host="linux-$arch"
    receipt="$RECEIPT_DIR/$host.tsv"
    rm -f "$receipt"
    rm -rf "$RECEIPT_DIR/$host"
    logdir="$SCRATCH_ROOT/$COMMIT/$host"
    rm -rf "$logdir"
    mkdir -p "$logdir"
    printf 'qualify: measuring %s at %s (cap_ms=%s jobs=%s)\n' "$host" "$COMMIT" "$CAP_MS" "${JOBS:-auto}"
    st=0
    CAP_MS="$CAP_MS" JOBS="$JOBS" PACK_JOBS="$PACK_JOBS" CORPUS_LIMIT="$CORPUS_LIMIT" CR_SEEDS="$CR_SEEDS" WC_SEEDS="$WC_SEEDS" \
        QUALIFY_LINUX_BUILD="$LINUX_BUILD_DIR" QUALIFY_RESUME="$RESUME" \
        sh "$ROOT/dev/qualify/linux.sh" "$arch" "$COMMIT" "$receipt" > "$logdir/run.log" 2>&1 || st=$?
    publish_file_receipts "$host" "$LINUX_BUILD_DIR/$arch/out/receipts/$host"
    linux_logs="$LINUX_BUILD_DIR/$arch/out/logs"
    if [ -d "$linux_logs" ]; then
        cp -R "$linux_logs" "$logdir/logs" 2>/dev/null || true
    fi
    if [ "$st" -ne 0 ]; then
        printf 'qualify: %s measurement failed (exit %s); log %s\n' "$host" "$st" "$logdir/run.log" >&2
    fi
    printf 'qualify: %s done; receipt %s; log %s\n' "$host" "$receipt" "$logdir/run.log"
}

if [ -z "$(uname -m)" ]; then
    printf 'qualify: cannot determine host architecture\n' >&2
    exit 1
fi

for host in $HOSTS; do
    case "$host" in
        macos-arm64)
            measure_macos || true
            ;;
        linux-amd64)
            measure_linux amd64 || true
            ;;
        linux-arm64)
            measure_linux arm64 || true
            ;;
        *)
            printf 'qualify: unknown host %s (use macos-arm64 linux-amd64 linux-arm64)\n' "$host" >&2
            ;;
    esac
done

sh "$ROOT/dev/qualify/summarize.sh" "$RECEIPT_DIR" "$SUMMARY"

XSH_BIN=${QUALIFY_XSH:-$ROOT/.work/tools/xsh}
if [ ! -x "$XSH_BIN" ]; then
    XSH_BIN="$PRIMARY/.work/tools/xsh"
fi
cd "$ROOT"
gate=0
"$XSH_BIN" dev/qualify/gate.xsh --receipts "$RECEIPT_DIR" --summary "$SUMMARY" --commit "$COMMIT" || gate=$?
exit "$gate"
