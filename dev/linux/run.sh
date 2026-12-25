#!/bin/sh
# Runs make check, interop, differential, controls and conformance on Linux musl in a pinned
# Alpine container, using the pinned tools for each target, and writes a receipt. With no
# arguments it tests the host architecture; pass amd64 and/or arm64 to select targets.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
PRIMARY=$(dirname -- "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")
IMAGE=alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc
DOCKER=${DOCKER:-docker}
REVISION=${LINUX_REVISION:-HEAD}
RECEIPT_DIR=${LINUX_RECEIPT_DIR:-$PRIMARY/.work/tmp/linux-receipts}
BUILD_DIR=$PRIMARY/.work/tmp/linux-build

fail() {
    printf 'linux: %s\n' "$*" >&2
    exit 1
}

HOST_ARCH=$(uname -m)
case "$HOST_ARCH" in
    arm64|aarch64) host=arm64 ;;
    x86_64|amd64) host=amd64 ;;
    *) host=$HOST_ARCH ;;
esac

if [ "$#" -gt 0 ]; then
    ARCHES=$*
else
    ARCHES=$host
fi
for arch in $ARCHES; do
    case "$arch" in
        amd64|arm64) ;;
        *) fail "unknown architecture $arch (use amd64 or arm64)" ;;
    esac
done

if ! command -v "$DOCKER" >/dev/null 2>&1; then
    printf 'linux: not run (missing container runtime %s)\n' "$DOCKER" >&2
    exit 1
fi
if ! "$DOCKER" info >/dev/null 2>&1; then
    printf 'linux: not run (container runtime %s is not reachable)\n' "$DOCKER" >&2
    exit 1
fi

COMMIT=$(git -C "$ROOT" rev-parse --verify "$REVISION^{commit}") || fail "unknown revision $REVISION"
ADAPTER_STAMP=$(cat "$ROOT/dev/oracle/adapter.c" "$ROOT/dev/oracle/build.sh" | PATH="$PATH:/sbin" sha256sum | awk '{print $1}')
mkdir -p "$RECEIPT_DIR"

CONTAINER_BODY=$(cat <<'EOF'
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/tmp
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=safe.directory
export GIT_CONFIG_VALUE_0='*'
if [ "$EMULATED" = no ] && grep -qi 'QEMU Virtual CPU' /proc/cpuinfo 2>/dev/null; then
    EMULATED=yes
fi
receipt=/out/$ARCH.tsv
results=/tmp/results.tsv
: > "$results"
failed=0

field() {
    printf '%s\t%s\n' "$1" "$2"
}

write_receipt() {
    result=$1
    {
        field commit "$COMMIT"
        field platform "$PLATFORM"
        field arch "$(uname -m)"
        field host_arch "$HOST_ARCH"
        field emulated "$EMULATED"
        field image "$IMAGE"
        field distribution "Alpine $(cat /etc/alpine-release)"
        field libc "$(ldd --version 2>&1 | head -n 2 | tr '\n' ' ' | awk '{ sub(/ $/, ""); print }')"
        field kernel "$(uname -r)"
        field xsh_sha256 "$(sha256sum .work/tools/xsh 2>/dev/null | cut -d' ' -f1)"
        field xsht_sha256 "$(sha256sum .work/tools/xsht 2>/dev/null | cut -d' ' -f1)"
        field xsh_version "$(.work/tools/xsh -V 2>/dev/null | head -n 1)"
        field xsht_version "$(.work/tools/xsht -V 2>/dev/null | head -n 1)"
        field compiler "$(gcc --version 2>&1 | head -n 1)"
        field result "$result"
        while IFS="$(printf '\t')" read -r name status seconds; do
            field "check_$name" "$status $seconds s"
        done < "$results"
    } > "$receipt"
    cat "$receipt"
}

if [ "$APK_STATUS" -ne 0 ]; then
    cat /out/$ARCH-apk.log >&2
    write_receipt "fail (apk)"
    exit 1
fi
rm -f /out/$ARCH-apk.log

if ! sh dev/setup.sh > /out/$ARCH-setup.log 2>&1; then
    cat /out/$ARCH-setup.log >&2
    write_receipt "fail (setup)"
    exit 1
fi
cat /out/$ARCH-setup.log
rm -f /out/$ARCH-setup.log
printf '%s\n' "$ADAPTER_STAMP" > .work/oracle/adapter.stamp

run_check() {
    name=$1
    shift
    log=/out/$ARCH-$name.log
    start=$(date +%s)
    st=0
    "$@" > "$log" 2>&1 || st=$?
    seconds=$(( $(date +%s) - start ))
    cat "$log"
    if [ "$st" -eq 0 ]; then
        printf '%s\tpass\t%s\n' "$name" "$seconds" >> "$results"
        rm -f "$log"
    else
        printf '%s\tfail\t%s\n' "$name" "$seconds" >> "$results"
        failed=1
    fi
}

run_check check make check
run_check interop make interop
run_check differential make differential
run_check controls make controls
run_check conformance make conformance

if [ "$failed" -eq 0 ]; then
    write_receipt "pass"
else
    write_receipt "fail"
fi
exit "$failed"
EOF
)
CONTAINER_SCRIPT=$(cat <<'EOF'
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
apk_status=0
apk add --no-cache build-base git curl su-exec > /out/$ARCH-apk.log 2>&1 || apk_status=$?
if [ "$apk_status" -eq 0 ]; then
    APK_STATUS=0 exec su-exec "$HOST_UID:$HOST_GID" sh -c "$BODY"
fi
APK_STATUS=$apk_status exec sh -c "$BODY"
EOF
)

overall=0
for arch in $ARCHES; do
    case "$arch" in
        amd64) platform=linux/amd64; target=x86_64-linux-musl ;;
        arm64) platform=linux/arm64; target=aarch64-linux-musl ;;
    esac
    if [ "$host" = "$arch" ]; then emulated=no; else emulated=yes; fi

    scratch=$BUILD_DIR/$arch
    rm -rf "$scratch/src"
    mkdir -p "$scratch/src" "$scratch/cache/tools" "$scratch/cache/src" "$scratch/cache/oracle"
    git -C "$ROOT" archive "$COMMIT" | tar -x -C "$scratch/src"
    git init -q "$scratch/src"
    mkdir -p "$scratch/src/.work/tools" "$scratch/src/.work/src" "$scratch/src/.work/oracle" "$scratch/src/.work/tmp"

    stamp_file=$scratch/cache/oracle/adapter.stamp
    cached=$(cat "$stamp_file" 2>/dev/null) || cached=
    if [ "$cached" != "$ADAPTER_STAMP" ]; then
        rm -f "$scratch/cache/oracle/adapter" "$stamp_file"
    fi

    receipt=$RECEIPT_DIR/$arch.tsv
    rm -f "$receipt" "$RECEIPT_DIR/$arch-"*.log
    printf 'linux: %s (%s), target %s, image %s, emulated %s\n' "$arch" "$platform" "$target" "$IMAGE" "$emulated"
    st=0
    "$DOCKER" run --rm --platform "$platform" \
        -e ARCH="$arch" -e PLATFORM="$platform" -e TARGET="$target" \
        -e COMMIT="$COMMIT" -e IMAGE="$IMAGE" -e EMULATED="$emulated" -e HOST_ARCH="$HOST_ARCH" \
        -e ADAPTER_STAMP="$ADAPTER_STAMP" \
        -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" -e BODY="$CONTAINER_BODY" \
        -v "$scratch/src:/src" \
        -v "$scratch/cache/tools:/src/.work/tools" \
        -v "$scratch/cache/src:/src/.work/src" \
        -v "$scratch/cache/oracle:/src/.work/oracle" \
        -v "$RECEIPT_DIR:/out" \
        -w /src "$IMAGE" sh -c "$CONTAINER_SCRIPT" || st=$?
    if [ ! -f "$receipt" ]; then
        printf 'linux: %s did not write a receipt (container exit %s)\n' "$arch" "$st" >&2
        exit 1
    fi
    if [ "$st" -ne 0 ]; then
        printf 'linux: %s failed (container exit %s); receipt %s\n' "$arch" "$st" "$receipt" >&2
        overall=1
    else
        printf 'linux: %s passed; receipt %s\n' "$arch" "$receipt"
    fi
done
exit "$overall"
