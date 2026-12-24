# Correctness hillclimb

Model: [xgit worker loop](https://github.com/laputa-systems/xgit/blob/91631d9b53e3fde91bd7b6bc1a149db6054785f6/docs/hillclimb.md), [xts admission](https://github.com/laputa-systems/xts/blob/96e04ea1541e158e87a709395b448d3afd39169b/docs/roadmap.md). The score comes from independent executable evidence, not narrative or LOC.

## Bootstrap machinery and target contract

Today make check-ledger, status, next and brief are implemented by a tiny portable awk bootstrap; they only read the seed graph, not test results. Pending units are not passed. C0 replaces/extends it with a native XSH conformance harness (Buildlib profiles smoke, conformance, reference, interop, fault, full; performance added after C6). Do not add a second general scheduler or permanent Python stack. Bootstrap Make/awk are removable convenience wrappers.

C0 implements commands: make oracle (acquire/verify/build pinned inputs into .work/src; offline run separate); make baseline (oracle twice + independent controls); make claim UNIT=id (publish hill/id via usr worktree); make unit UNIT=id (selected case IDs plus transitive caller/sibling regressions, exact candidate); make show UNIT=id CASE=id (replay with seed, fixture, typed expected/actual, oracle command); make blockers UNIT=id (group first causal failures); make sweep (all admitted rows, deterministic heldouts); make pure (native-only, oracle inaccessible to product); make land UNIT="a b" (merge disjoint candidates in scratch, check exact merged head, then non-force publish with expected-head check). A failed merge/test leaves main unchanged. No target may print success before implementation. Runner budgets resources globally via existing usr machinery; bounded time, memory, disk and process limits, preserve logs on failure. No network during test execution.

## Ledger

units.tsv is dispatch graph, modules.tsv exclusive concept ownership, suites.tsv seed suite families (not case counts). C0 expands suites to an immutable case inventory with stable IDs, source revision/path/case key, unit, capability, required/conditional/excluded, reason and oracle mode. All discovered tests have an explicit disposition; unknown/new tests are unreviewed, not green. Freeze oracle-pass denominator before implementing. Oracle failure/flakiness is reported separately and must be independently resolved; required cases cannot quietly disappear. Record baseline and debt separately, native/unsupported/divergent/blocked/not-run/infra-error distinctly; delegated/fixture-only passes never native. Score = native required passes / all frozen required cases; publish raw counts by capability and suite, including required-but-unrunnable cases; no aggregate claim without complete denominator. Required failure or not-run prevents C6.

One result receipt per exact head and environment: tool/source/case-manifest hashes, commands, host/FS, seeds, duration only as execution metadata (not a performance gate), pass/fail/skip/reason, expected/actual digest, artifact path. Track baseline/debt in Git; bulky reproducible artifacts .work ignored. The coordinator owns receipts and updates unit state only after verifying evidence (accepted means unit gate met, not all descendants complete). New required debt may reopen accepted units.

## Worker loop

1. Read brief, nearest pinned SQLite source/test, donor and provenance. Start from smallest causal red; add independent reference fixture before implementation.
2. Make smallest semantic change within owned files. Explicit Unsupported before mutation until implemented; never catch refusal to route elsewhere.
3. Run unit, replay first failure, minimize failing seed, fix root cause not expected output. Preserve all prior native tests.
4. Commit small exact-head-tested increments. Report commands/exit statuses, native pass and debt counts, source notices, remaining blockers, final ACCEPTANCE: met/not met. Push only assigned branch, never rewrite main.
5. Stop and report missing shared contract, XSH primitive, oracle inconsistency, licensing concern or three failed attempts at same reasoning problem. Provide standalone XSH repro; coordinator reassigns specialist or integrates primitive. No fallback.
6. Coordinator reads full diff; inspect test weakening, fixture recognition, private duplicate implementations, false success, unbounded reads, incorrect SQL error paths, writes before validation, durability assumptions. Run affected tests and integrated exact-head checks; periodically full sweep, always at integration gates.

## Performance phase (locked until C6)

No speed target, microbenchmark campaign, allocation tuning, code-size tuning or performance ratchet before 100% admitted correctness. Resource exhaustion guards, memory safety, bounded streaming where required, durability and termination are semantic gates, not premature tuning.

After C6 use a single pinned qualified baseline, fixed workload manifests and reproducible setup. Measure equal work: prepared vs unprepared, point/range scan, join/group, batch inserts, transaction commit/checkpoint, cold/warm reads, FTS if admitted, realistic replay. Same schema, data, result digest, cache mode, sync and journal policies, fsync counts, host and storage. Separate runtime startup from steady-state; measure source/packaged bytes and marginal runtime footprint honestly. Compare interleaved paired trials (at least seven, more near noise); record raw samples, median/tails, CPU/RSS/IO/allocations if available. Busy/noisy runs inconclusive. Rank profile evidence, one change per experiment, reject correctness or durability regressions, revert changes lacking repeatable value. No benchmark-specific shortcuts, less durable settings, dropped work, or silently smaller fixtures.
