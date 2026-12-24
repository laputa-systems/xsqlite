#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
ADAPTER="$ROOT/.work/oracle/adapter"
SCRATCH="$ROOT/.work/tmp/controls"
COMPARE="$SCRIPT_DIR/compare.sh"

fail() {
    echo "run.sh: $*" >&2
    exit 1
}

[ -x "$ADAPTER" ] || fail "missing adapter: $ADAPTER (run sh dev/oracle/build.sh)"
cd "$ROOT"
rm -rf "$SCRATCH"
mkdir -p "$SCRATCH"

positive_count=0
while IFS= read -r name; do
    [ -n "$name" ] || fail "empty case name in cases.list"
    input="$SCRIPT_DIR/fixtures/positive/$name.in"
    expected="$SCRIPT_DIR/fixtures/positive/$name.expected"
    actual="$SCRATCH/$name.out"
    [ -f "$input" ] || fail "missing positive input: $input"
    [ -f "$expected" ] || fail "missing expected output: $expected"
    if ! "$ADAPTER" < "$input" > "$actual"; then
        fail "adapter failed on positive case: $name"
    fi
    sh "$COMPARE" "$expected" "$actual" || fail "positive case mismatch: $name"
    positive_count=$((positive_count + 1))
done < "$SCRIPT_DIR/cases.list"
[ "$positive_count" -gt 0 ] || fail "no positive cases configured"

for input in "$SCRIPT_DIR"/fixtures/positive/*.in; do
    base=$(basename "$input" .in)
    grep -qxF "$base" "$SCRIPT_DIR/cases.list" || fail "positive fixture not in cases.list: $base"
done

negative_count=0
while IFS= read -r name; do
    [ -n "$name" ] || fail "empty negative name in negatives.list"
    expected="$SCRIPT_DIR/fixtures/negative/$name.expected"
    candidate="$SCRIPT_DIR/fixtures/negative/$name.candidate"
    [ -f "$expected" ] || fail "missing negative expected: $expected"
    [ -f "$candidate" ] || fail "missing negative candidate: $candidate"
    sh "$COMPARE" "$expected" "$expected" >/dev/null 2>&1 || fail "comparator rejects expected itself: $name"
    if sh "$COMPARE" "$expected" "$candidate" >/dev/null 2>&1; then
        fail "comparator accepted negative control: $name"
    fi
    negative_count=$((negative_count + 1))
done < "$SCRIPT_DIR/negatives.list"
[ "$negative_count" -gt 0 ] || fail "no negative controls configured"

for expected in "$SCRIPT_DIR"/fixtures/negative/*.expected; do
    base=$(basename "$expected" .expected)
    grep -qxF "$base" "$SCRIPT_DIR/negatives.list" || fail "negative fixture not in negatives.list: $base"
done

malformed_count=0
for input in "$SCRIPT_DIR"/fixtures/malformed/*.in; do
    if "$ADAPTER" < "$input" >/dev/null 2>&1; then
        fail "adapter accepted malformed input: $(basename "$input")"
    fi
    malformed_count=$((malformed_count + 1))
done

printf 'open\tc\t3a6d656d6f72793a\trwc\000\n' > "$SCRATCH/embedded_nul.in"
if "$ADAPTER" < "$SCRATCH/embedded_nul.in" >/dev/null 2>&1; then
    fail "adapter accepted embedded NUL input"
fi
malformed_count=$((malformed_count + 1))

awk 'BEGIN { printf "open\tc\t"; for (i = 0; i < 1100000; i++) printf "61"; printf "\trwc\n" }' > "$SCRATCH/overlong_line.in"
if "$ADAPTER" < "$SCRATCH/overlong_line.in" >/dev/null 2>&1; then
    fail "adapter accepted overlong input line"
fi
malformed_count=$((malformed_count + 1))

echo "controls passed: positive=$positive_count negative=$negative_count malformed=$malformed_count"
