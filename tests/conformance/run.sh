#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
SCRATCH="$ROOT/.work/tmp/conformance-controls"
ADAPTER="$ROOT/.work/oracle/adapter"

fail() {
    echo "tests/conformance/run.sh: $*" >&2
    exit 1
}

if [ -n "${XSH_BIN:-}" ]; then
    XSH="$XSH_BIN"
elif [ -x "$ROOT/.work/tools/xsh" ]; then
    XSH="$ROOT/.work/tools/xsh"
elif [ -x "$ROOT/../../tools/xsh" ]; then
    XSH="$ROOT/../../tools/xsh"
else
    fail "missing pinned xsh (set XSH_BIN)"
fi
[ -x "$ADAPTER" ] || fail "missing oracle adapter: $ADAPTER (run make oracle)"
cd "$ROOT"

rm -rf "$SCRATCH"
mkdir -p "$SCRATCH/tmp" "$SCRATCH/reports" "$SCRATCH/corpus/test" "$SCRATCH/drivers"
ORACLE="$ADAPTER"
CONTROL_TMP="$SCRATCH/tmp"
export ORACLE CONTROL_TMP

cat > "$SCRATCH/corpus/test/one.test" <<'EOF'
statement ok
CREATE TABLE t(a INTEGER);

statement ok
INSERT INTO t VALUES(7);

query I nosort
SELECT a FROM t
----
7
EOF

cat > "$SCRATCH/corpus/test/two.test" <<'EOF'
statement ok
CREATE TABLE t(a INTEGER);

statement ok
INSERT INTO t VALUES(7);

statement ok
INSERT INTO t VALUES(8);

query I rowsort
SELECT a FROM t
----
7
8
EOF

ZERO_SHA=0000000000000000000000000000000000000000000000000000000000000000
{
    printf '# id\tsource_revision\tpath\tsha256\tstatements\tqueries\tunit\tcapability\tdisposition\treason\n'
    printf 'slt:one\tfixture\ttest/one.test\t%s\t2\t1\tselect\tselect\trequired\tfixture\n' "$ZERO_SHA"
    printf 'slt:two\tfixture\ttest/two.test\t%s\t3\t1\tselect\tselect\trequired\tfixture\n' "$ZERO_SHA"
} > "$SCRATCH/cases.tsv"
printf '# id\tsource_revision\tpath\tsha256\tstatements\tqueries\tunit\tcapability\tdisposition\treason\n' > "$SCRATCH/cases_missing.tsv"
printf 'slt:two\tfixture\ttest/two.test\t%s\t3\t1\tselect\tselect\trequired\tfixture\n' "$ZERO_SHA" >> "$SCRATCH/cases_missing.tsv"

cat > "$SCRATCH/drivers/wrong_value.sh" <<'EOF'
#!/bin/sh
set -eu
"$ORACLE" | awk 'BEGIN { FS = "\t" } $0 == "row\ti7" { print "row\ti8"; fflush(); next } { print; fflush() }'
EOF
cat > "$SCRATCH/drivers/wrong_type.sh" <<'EOF'
#!/bin/sh
set -eu
"$ORACLE" | awk 'BEGIN { FS = "\t" } $0 == "row\ti7" { print "row\tt37"; fflush(); next } { print; fflush() }'
EOF
cat > "$SCRATCH/drivers/missing_record.sh" <<'EOF'
#!/bin/sh
set -eu
"$ORACLE" | awk '$0 == "row\ti8" { next } { print; fflush() }'
EOF
cat > "$SCRATCH/drivers/truncated.sh" <<'EOF'
#!/bin/sh
set -eu
printf 'end\ncols\t\nrow\ti2'
exit 0
EOF
cat > "$SCRATCH/drivers/timeout.sh" <<'EOF'
#!/bin/sh
set -eu
sleep 2
exit 0
EOF
cat > "$SCRATCH/drivers/canned.sh" <<'EOF'
#!/bin/sh
set -eu
printf 'end\ncols\t\nrow\ti999\ndone\t0\t0\nend\n'
sleep 2
EOF
chmod +x "$SCRATCH/drivers/"*.sh

controls=0

run_selected() {
    RUN_NAME=$1
    RUN_DRIVER=$2
    RUN_SELECT=$3
    RUN_TIMEOUT=${4:-10000}
    RUN_OUT="$SCRATCH/reports/$RUN_NAME.tsv"
    RUN_LOG="$SCRATCH/reports/$RUN_NAME.log"
    if XSQLITE_ORACLE_DRIVER="$RUN_DRIVER" "$XSH" "$ROOT/dev/conformance/run.xsh" \
        --driver oracle --inventory "$SCRATCH/cases.tsv" --corpus "$SCRATCH/corpus" \
        --out "$RUN_OUT" --select "$RUN_SELECT" --file-timeout-ms "$RUN_TIMEOUT" \
        > "$RUN_LOG" 2>&1; then
        RUN_STATUS=0
    else
        RUN_STATUS=$?
    fi
}

report_outcome() {
    awk -F '\t' -v id="$2" '$1 == id { print $6; found = 1 } END { if (!found) exit 1 }' "$1"
}

expect_not_pass() {
    CONTROL=$1
    CONTROL_ID=$2
    CONTROL_OUTCOME=$3
    [ "$RUN_STATUS" -ne 0 ] || fail "$CONTROL: expected nonzero exit"
    [ -f "$RUN_OUT" ] || fail "$CONTROL: missing report"
    GOT=$(report_outcome "$RUN_OUT" "$CONTROL_ID") || fail "$CONTROL: missing report row"
    [ "$GOT" != "pass" ] || fail "$CONTROL: reported pass"
    [ "$GOT" = "$CONTROL_OUTCOME" ] || fail "$CONTROL: expected outcome $CONTROL_OUTCOME, got $GOT"
    controls=$((controls + 1))
}

run_selected good "$ADAPTER" test/one.test 5000
[ "$RUN_STATUS" -eq 0 ] || fail "good oracle baseline failed: $(cat "$RUN_LOG")"
[ "$(report_outcome "$RUN_OUT" slt:one)" = "pass" ] || fail "good oracle baseline did not pass"
[ "$(report_outcome "$RUN_OUT" slt:two)" = "not-run" ] || fail "unselected inventory row was not not-run"
grep -q '^# engine	oracle' "$RUN_OUT" || fail "report missing engine metadata"
grep -q '^# engine_revision	SQLite 3.54.1' "$RUN_OUT" || fail "report missing exact engine revision"
grep -q '^# corpus_revision	fixture' "$RUN_OUT" || fail "report missing corpus revision"
awk -F '\t' '$1 == "slt:one" { if ($7 != 3 || $9 != 3) exit 1; found = 1 } END { if (!found) exit 1 }' "$RUN_OUT" \
    || fail "good oracle baseline counts incorrect"
controls=$((controls + 1))

run_selected wrong_value "$SCRATCH/drivers/wrong_value.sh" test/one.test 5000
expect_not_pass wrong_value slt:one divergent

run_selected wrong_type "$SCRATCH/drivers/wrong_type.sh" test/one.test 5000
expect_not_pass wrong_type slt:one divergent

run_selected missing_record "$SCRATCH/drivers/missing_record.sh" test/two.test 5000
expect_not_pass missing_record slt:two divergent

run_selected truncated "$SCRATCH/drivers/truncated.sh" test/one.test 2000
expect_not_pass truncated slt:one crashed

run_selected timeout "$SCRATCH/drivers/timeout.sh" test/one.test 300
expect_not_pass timeout slt:one timeout

run_selected canned "$SCRATCH/drivers/canned.sh" test/one.test 2000
expect_not_pass canned slt:one crashed

if XSQLITE_ORACLE_DRIVER="$ADAPTER" "$XSH" "$ROOT/dev/conformance/run.xsh" \
    --driver oracle --inventory "$SCRATCH/cases_missing.tsv" --corpus "$SCRATCH/corpus" \
    --out "$SCRATCH/reports/missing_inventory.tsv" --select test/one.test \
    > "$SCRATCH/reports/missing_inventory.log" 2>&1; then
    fail "missing inventory row control was accepted"
fi
grep -q 'missing inventory row' "$SCRATCH/reports/missing_inventory.log" \
    || fail "missing inventory row control did not name the missing row"
controls=$((controls + 1))

cp -R "$SCRATCH/corpus" "$SCRATCH/inv_corpus"
"$XSH" "$ROOT/dev/conformance/inventory.xsh" --corpus "$SCRATCH/inv_corpus" \
    --out "$SCRATCH/inv_cases.tsv" --revision fixture > "$SCRATCH/reports/inventory_write.log" 2>&1 \
    || fail "inventory write failed"
"$XSH" "$ROOT/dev/conformance/inventory.xsh" --verify --corpus "$SCRATCH/inv_corpus" \
    --out "$SCRATCH/inv_cases.tsv" > "$SCRATCH/reports/inventory_verify.log" 2>&1 \
    || fail "inventory verify rejected unchanged corpus"
controls=$((controls + 1))

for variant in missing added changed; do
    cp -R "$SCRATCH/inv_corpus" "$SCRATCH/inv_$variant"
done
rm "$SCRATCH/inv_missing/test/two.test"
cp "$SCRATCH/inv_corpus/test/one.test" "$SCRATCH/inv_added/test/extra.test"
printf '\n# changed\n' >> "$SCRATCH/inv_changed/test/one.test"
for variant in missing added changed; do
    if "$XSH" "$ROOT/dev/conformance/inventory.xsh" --verify --corpus "$SCRATCH/inv_$variant" \
        --out "$SCRATCH/inv_cases.tsv" > "$SCRATCH/reports/inventory_$variant.log" 2>&1; then
        fail "inventory verify accepted $variant corpus"
    fi
    controls=$((controls + 1))
done

mkdir -p "$SCRATCH/purity_direct/src" "$SCRATCH/purity_alias/src" \
    "$SCRATCH/purity_import/src" "$SCRATCH/purity_clean/src"
cat > "$SCRATCH/purity_direct/src/main.xsh" <<'EOF'
proc f() {
  let db = sqlite.memory()?
  print db
}
EOF
cat > "$SCRATCH/purity_alias/src/main.xsh" <<'EOF'
use sqlite as db
proc f() {
  let handle = db.memory()?
  print handle
}
EOF
cat > "$SCRATCH/purity_import/src/main.xsh" <<'EOF'
use src.helper
proc f() { helper.open_db() }
EOF
cat > "$SCRATCH/purity_import/src/helper.xsh" <<'EOF'
export proc open_db() {
  let db = sqlite.memory()?
  print db
}
EOF
cat > "$SCRATCH/purity_clean/src/main.xsh" <<'EOF'
export pure add(a: Int, b: Int) -> Int { a + b }
EOF

run_purity() {
    PURITY_NAME=$1
    PURITY_ROOT=$2
    PURITY_LOG="$SCRATCH/reports/purity_$PURITY_NAME.log"
    if "$XSH" "$ROOT/dev/conformance/purity.xsh" "$PURITY_ROOT" > "$PURITY_LOG" 2>&1; then
        PURITY_STATUS=0
    else
        PURITY_STATUS=$?
    fi
    grep -q 'XSH has no build without sqlite, so this is a static audit' "$PURITY_LOG" \
        || fail "purity $PURITY_NAME did not state the static audit limitation"
}

for name in direct alias import; do
    run_purity "$name" "$SCRATCH/purity_$name"
    [ "$PURITY_STATUS" -ne 0 ] || fail "purity accepted $name sqlite use"
    controls=$((controls + 1))
done
run_purity clean "$SCRATCH/purity_clean"
[ "$PURITY_STATUS" -eq 0 ] || fail "purity rejected clean source"
controls=$((controls + 1))

echo "conformance controls passed: $controls"
