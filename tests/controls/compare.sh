#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "usage: compare.sh EXPECTED ACTUAL" >&2
    exit 2
fi

EXPECTED=$1
ACTUAL=$2
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

for file in "$EXPECTED" "$ACTUAL"; do
    if [ ! -f "$file" ]; then
        echo "compare.sh: missing file: $file" >&2
        exit 1
    fi
    if ! awk -v filename="$file" -f "$SCRIPT_DIR/validate.awk" "$file"; then
        echo "compare.sh: rejected malformed protocol: $file" >&2
        exit 1
    fi
done

if cmp -s "$EXPECTED" "$ACTUAL"; then
    exit 0
fi

echo "compare.sh: mismatch between $EXPECTED and $ACTUAL" >&2
diff -u "$EXPECTED" "$ACTUAL" | head -n 30 >&2 || true
exit 1
