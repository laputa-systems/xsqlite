#!/bin/sh
# Runs one Linux qualification host (amd64 or arm64 musl) inside the pinned
# Alpine container, from a fresh git archive of COMMIT, and writes its receipt.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
PRIMARY=$(dirname -- "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")
IMAGE=alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc
DOCKER=${DOCKER:-docker}
ARCH=${1:?usage: linux.sh ARCH COMMIT RECEIPT}
COMMIT=${2:?usage: linux.sh ARCH COMMIT RECEIPT}
RECEIPT=${3:?usage: linux.sh ARCH COMMIT RECEIPT}
CAP_MS=${CAP_MS:-900000}
PACK_JOBS=${PACK_JOBS:-4}
JOBS=${JOBS:-}
CORPUS_LIMIT=${CORPUS_LIMIT:-}
CR_SEEDS=${CR_SEEDS:-}
WC_SEEDS=${WC_SEEDS:-}
RESUME=${QUALIFY_RESUME:-0}
BUILD_DIR=${QUALIFY_LINUX_BUILD:-$PRIMARY/.work/tmp/linux-build}

case "$ARCH" in
    amd64)
        platform=linux/amd64
        host=linux-amd64
        ;;
    arm64)
        platform=linux/arm64
        host=linux-arm64
        ;;
    *)
        printf 'linux: unknown architecture %s (use amd64 or arm64)\n' "$ARCH" >&2
        exit 2
        ;;
esac

HOST_ARCH=$(uname -m)
case "$HOST_ARCH" in
    arm64|aarch64) host_arch=arm64 ;;
    x86_64|amd64) host_arch=amd64 ;;
    *) host_arch=$HOST_ARCH ;;
esac
if [ "$host_arch" = "$ARCH" ]; then
    emulated=no
else
    emulated=yes
fi

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        PATH="$PATH:/sbin" sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

write_fail_receipt() {
    reason=$1
    mkdir -p "$(dirname -- "$RECEIPT")"
    tmp="$RECEIPT.tmp.$$"
    {
        printf 'schema\tqualification-receipt/2\n'
        printf 'commit\t%s\n' "$COMMIT"
        printf 'host\t%s\n' "$host"
        printf 'platform\t%s\n' "$platform"
        printf 'arch\t%s\n' "$ARCH"
        printf 'libc\t%s\n' "unavailable"
        printf 'kernel\t%s\n' "unavailable"
        printf 'distribution\t%s\n' "unavailable"
        printf 'image\t%s\n' "$IMAGE"
        printf 'emulated\t%s\n' "$emulated"
        printf 'cap_ms\t%s\n' "$CAP_MS"
        printf 'durability_profile\tdurable\n'
        printf 'excluded_profiles\tunsafe\n'
        printf 'crash_profile\tdurable\n'
        printf 'wal_profile\tdurable\n'
        printf 'error\t%s\n' "$reason"
        printf 'result\tfail\n'
    } > "$tmp"
    mv "$tmp" "$RECEIPT"
    printf 'linux: %s failed: %s\n' "$ARCH" "$reason" >&2
}

if ! command -v "$DOCKER" >/dev/null 2>&1; then
    write_fail_receipt "missing container runtime $DOCKER"
    exit 1
fi
if ! "$DOCKER" info >/dev/null 2>&1; then
    write_fail_receipt "container runtime $DOCKER is not reachable"
    exit 1
fi

ADAPTER_STAMP=$(cat "$ROOT/dev/oracle/adapter.c" "$ROOT/dev/oracle/build.sh" | PATH="$PATH:/sbin" sha256sum | awk '{print $1}')
scratch="$BUILD_DIR/$ARCH"
rm -rf "$scratch/src" "$scratch/out/logs"
rm -f "$scratch/out/$host.tsv" "$scratch/out/apk.log"
mkdir -p "$scratch/src" "$scratch/cache/tools" "$scratch/cache/src" "$scratch/cache/oracle" "$scratch/out/logs" "$scratch/out/receipts"
git -C "$ROOT" archive "$COMMIT" | tar -x -C "$scratch/src"
git init -q "$scratch/src"
mkdir -p "$scratch/src/.work/tools" "$scratch/src/.work/src" "$scratch/src/.work/oracle" "$scratch/src/.work/tmp"

if [ ! -d "$scratch/cache/src/sqllogictest" ]; then
    cp -R "$PRIMARY/.work/src/sqllogictest" "$scratch/cache/src/sqllogictest"
fi
if [ ! -s "$scratch/cache/src/libsqlite3-sys-0.40.0.crate" ]; then
    for candidate in "$PRIMARY/.work/src/libsqlite3-sys-0.40.0.crate" "$HOME"/.cargo/registry/cache/index.crates.io-*/libsqlite3-sys-0.40.0.crate; do
        if [ -f "$candidate" ]; then
            cp "$candidate" "$scratch/cache/src/libsqlite3-sys-0.40.0.crate"
            break
        fi
    done
fi
stamp_file="$scratch/cache/oracle/adapter.stamp"
cached=$(cat "$stamp_file" 2>/dev/null) || cached=
if [ "$cached" != "$ADAPTER_STAMP" ]; then
    rm -f "$scratch/cache/oracle/adapter" "$stamp_file"
fi

out="$scratch/out"
mkdir -p "$out/logs"
st=0
"$DOCKER" run --rm --platform "$platform" \
    --tmpfs /src/.work/tmp:rw,exec \
    -e ARCH="$ARCH" -e HOST="$host" -e COMMIT="$COMMIT" -e RECEIPT="/out/$host.tsv" \
    -e EMULATED="$emulated" -e IMAGE="$IMAGE" -e CAP_MS="$CAP_MS" -e JOBS="$JOBS" \
    -e PACK_JOBS="$PACK_JOBS" -e CORPUS_LIMIT="$CORPUS_LIMIT" -e CR_SEEDS="$CR_SEEDS" -e WC_SEEDS="$WC_SEEDS" \
    -e QUALIFY_RESUME="$RESUME" \
    -e ADAPTER_STAMP="$ADAPTER_STAMP" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    -e LOGDIR="/out/logs" \
    -v "$scratch/src:/src" \
    -v "$scratch/cache/tools:/src/.work/tools" \
    -v "$scratch/cache/src:/src/.work/src" \
    -v "$scratch/cache/oracle:/src/.work/oracle" \
    -v "$out:/out" \
    -w /src "$IMAGE" sh -c '
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/tmp
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=safe.directory
export GIT_CONFIG_VALUE_0="*"
if ! apk add --no-cache build-base make git curl su-exec > /out/apk.log 2>&1; then
    cat /out/apk.log >&2
    rm -f /out/apk.log
    exit 1
fi
rm -f /out/apk.log
exec su-exec "$HOST_UID:$HOST_GID" sh /src/dev/qualify/container.sh "$ARCH" "$HOST" "$COMMIT" "$RECEIPT"
' || st=$?

if [ -f "$out/$host.tsv" ]; then
    mkdir -p "$(dirname -- "$RECEIPT")"
    cp "$out/$host.tsv" "$RECEIPT.tmp.$$" && mv "$RECEIPT.tmp.$$" "$RECEIPT"
else
    write_fail_receipt "container exited $st without a receipt"
fi
if [ "$st" -ne 0 ]; then
    printf 'linux: %s container exit %s\n' "$ARCH" "$st" >&2
    exit 1
fi
printf 'linux: %s receipt %s\n' "$ARCH" "$RECEIPT"
