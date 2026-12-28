#!/bin/sh
# Runs the tractability profile scenarios and the affected correctness suites.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
XSH=.work/tools/xsh
XSHT=.work/tools/xsht
PATH="$(pwd)/.work/tools:$PATH"
export PATH
LOGS=.work/tmp/tractability-check
rm -rf "$LOGS"
mkdir -p "$LOGS"
status=0

CORPUS=.work/src/sqllogictest/test/index/in/10/slt_good_1.test
CORPUS_BETWEEN10=.work/src/sqllogictest/test/index/between/10/slt_good_0.test
CORPUS_BETWEEN100=.work/src/sqllogictest/test/index/between/100/slt_good_0.test
CORPUS_COMMUTE1000=.work/src/sqllogictest/test/index/commute/1000/slt_good_1.test
CORPUS_DELETE1000=.work/src/sqllogictest/test/index/delete/1000/slt_good_0.test
CORPUS_ORDERBY1000=.work/src/sqllogictest/test/index/orderby/1000/slt_good_0.test
CORPUS_ORDERBY_NOSORT1000=.work/src/sqllogictest/test/index/orderby_nosort/1000/slt_good_0.test
CORPUS_IN1000=.work/src/sqllogictest/test/index/in/1000/slt_good_0.test
profile_stage() {
    $XSHT check dev/tractability &&
    $XSH dev/tractability/profile.xsh &&
    $XSH dev/tractability/cli_delete_shape.xsh &&
    $XSH tests/rel/query/tractability_reference.xsh &&
    $XSH tests/rel/query/record_fast_reference.xsh &&
    $XSH tests/storage/tree/corruption_boundary_reference.xsh &&
    $XSH dev/conformance/run.xsh --render-fixture dev/tractability/rowsort_cases.tsv &&
    $XSH dev/tractability/bench_shapes.xsh --rows 1000 --budget-ms 120000 &&
    $XSH dev/tractability/bench_slt.xsh --rows 1000 --budget-ms 240000 &&
    $XSH dev/tractability/bench_delete.xsh --rows 200 --budget-ms 120000 &&
    $XSH dev/tractability/bench_delete.xsh --rows 200 --single-inserts --budget-ms 120000 &&
    if [ -f "$CORPUS" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS" --start 0 --end 60 --slow 3 --budget-ms 180000 --min-executed 59
    fi &&
    if [ -f "$CORPUS_BETWEEN10" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_BETWEEN10" --start 0 --end 200 --slow 3 --budget-ms 60000 --min-executed 199
    fi &&
    if [ -f "$CORPUS_BETWEEN100" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_BETWEEN100" --start 160 --end 166 --slow 3 --budget-ms 60000 --min-executed 6 &&
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_BETWEEN100" --start 107 --end 124 --slow 3 --budget-ms 120000 --min-executed 17
    fi &&
    if [ -f "$CORPUS_COMMUTE1000" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_COMMUTE1000" --start 1022 --end 1042 --slow 3 --budget-ms 60000 --min-executed 20 &&
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_COMMUTE1000" --start 2000 --end 2050 --slow 3 --budget-ms 120000 --min-executed 50
    fi &&
    if [ -f "$CORPUS_DELETE1000" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_DELETE1000" --start 1020 --end 1026 --slow 3 --budget-ms 120000 --min-executed 6
    fi &&
    if [ -f "$CORPUS_ORDERBY1000" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_ORDERBY1000" --start 1024 --end 1049 --slow 3 --budget-ms 120000 --min-executed 25
    fi &&
    if [ -f "$CORPUS_ORDERBY_NOSORT1000" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_ORDERBY_NOSORT1000" --start 1201 --end 1226 --slow 3 --budget-ms 60000 --min-executed 25
    fi &&
    if [ -f "$CORPUS_IN1000" ]; then
        $XSH dev/tractability/corpus_profile.xsh "$CORPUS_IN1000" --start 1039 --end 1049 --slow 3 --budget-ms 120000 --min-executed 10
    fi
}
if ! profile_stage > "$LOGS/profile.log" 2>&1; then
    echo "tractability check: profile FAILED" >&2
    tail -40 "$LOGS/profile.log" >&2 || true
    status=1
fi

(
    $XSH tests/rel/query/core_reference.xsh
    $XSH tests/rel/query/join_reference.xsh
) > "$LOGS/core-join.log" 2>&1 &
pid_core_join=$!

(
    $XSH tests/rel/query/group_reference.xsh
    $XSH tests/rel/query/subquery_reference.xsh
) > "$LOGS/group-subquery.log" 2>&1 &
pid_group_subquery=$!

(
    $XSH tests/rel/query/compound_reference.xsh
    $XSH tests/rel/query/cte_reference.xsh
    $XSH tests/rel/query/window_reference.xsh
    $XSH tests/rel/operators/sort_reference.xsh
) > "$LOGS/compound-cte-window-sort.log" 2>&1 &
pid_operators=$!

(
    $XSH tests/rel/differential.xsh
    $XSH dev/replay/run.xsh --strict
) > "$LOGS/differential-replay.log" 2>&1 &
pid_differential_replay=$!

(
    sh dev/conformance/pack.sh both query_aggregate query_compound query_cte query_join query_select query_subquery query_window
) > "$LOGS/packs.log" 2>&1 &
pid_packs=$!

(
    $XSH tests/rel/dml/statement_atomicity_reference.xsh
    $XSH tests/rel/dml/update_delete_reference.xsh
    $XSH tests/rel/dml/foreign_key_reference.xsh
) > "$LOGS/dml.log" 2>&1 &
pid_dml=$!

report() {
    name=$1
    pid=$2
    if ! wait "$pid"; then
        echo "tractability check: $name FAILED" >&2
        tail -40 "$LOGS/$name.log" >&2 || true
        status=1
    fi
}

report core-join "$pid_core_join"
report group-subquery "$pid_group_subquery"
report compound-cte-window-sort "$pid_operators"
report differential-replay "$pid_differential_replay"
report packs "$pid_packs"
report dml "$pid_dml"

if [ "$status" -eq 0 ]; then
    grep -E '^(scenario|profile|corpus_profile|bench|total) ' "$LOGS/profile.log" || true
    echo "tractability check: PASS"
fi
exit "$status"
