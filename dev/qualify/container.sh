#!/bin/sh
# Runs inside a prepared Linux container as the invoking user: sets up the
# pinned tools, corpus and oracle for this commit and hands off to measure.sh.
set -u

ARCH=${1:?usage: container.sh ARCH HOST COMMIT RECEIPT}
HOST=${2:?usage: container.sh ARCH HOST COMMIT RECEIPT}
COMMIT=${3:?usage: container.sh ARCH HOST COMMIT RECEIPT}
RECEIPT=${4:?usage: container.sh ARCH HOST COMMIT RECEIPT}

export HOME=${HOME:-/tmp}
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
LOGDIR=${LOGDIR:-.work/tmp/qualify-logs}
mkdir -p "$LOGDIR"
export LOGDIR

if ! sh dev/setup.sh > "$LOGDIR/setup.log" 2>&1; then
    cat "$LOGDIR/setup.log" >&2
    exit 1
fi
if [ -f .work/oracle/adapter ] && [ -n "${ADAPTER_STAMP:-}" ]; then
    printf '%s\n' "$ADAPTER_STAMP" > .work/oracle/adapter.stamp
fi

COMMIT="$COMMIT" sh dev/qualify/measure.sh "$HOST" "$RECEIPT"
