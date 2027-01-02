# Working on a unit

Work is tracked in [typed tickets](../work/tickets/); conformance rows and
receipts are historical evidence, not a queue. The coordinator's side is in
[coordinating.md](coordinating.md).

## Loop

1. Read the assigned ticket, its prerequisites and any owner hold. Reconcile
   reservations before starting; a ticket alone is not a claim.
2. Work only within its scope. Read the relevant contracts and reference tests.
3. Write a reference case first, then make the smallest correction. Run the named
   check and the native tests and purity audit as applicable.
4. Commit small steps; before reporting, run `sh dev/scope.sh XSQL-N BASE`,
   using a base that contains the assigned ticket. Report commands, exit codes,
   comparisons, unsupported behavior and remaining failures.

## Rules

- Change only the paths in the ticket scope. If you need another file changed, such as a contract, stop and say exactly what and why.
- The engine is XSH only. Code under `src` must never reach the `sqlite` module, a process, the network or a foreign library. Tests may use SQLite as the reference. `make pure` checks this.
- SQLite 3.54.1 decides what is correct, not memory and not documentation of another version. When unsure, ask it in a scratch script. Its source is in `.work/src`; read it, do not copy it without its notice.
- What is not implemented fails with `Unsupported` and names the feature, before anything changes. Never return a guess, an empty result or a stub.
- Never weaken a test, delete a failing case, special-case a test's input, or widen a tolerance. If a test is wrong, show the SQLite output that proves it.
- Everything ends: bound loops over file content and user input with `transaction.Limits`.
- Only databases your own script created, only under `.work/tmp`. Never open a database that already exists on the machine.
- This repository is public. Never write names, paths, schema or SQL of private repositories, or paths under a home directory. `dev/scope.sh` checks for them.
- No performance work before gate C6.
- No code comments except external constraints and public contracts. Do not run a formatter.

Stop and report when a contract does not fit, XSH lacks something (attach a standalone script that shows it), SQLite contradicts itself, or the same problem has beaten you three times. Do not work around it.

## XSH notes

Run `xsht guide` before writing code, and look an API up before using it.

- Records cannot contain themselves; use an enum.
- A module with exports needs a `##!` header, and each export needs a `##` line directly above it.
- Call a procedure value directly, `run(a, b)`.
- Do not name a parameter after a standard module, such as `env`.
- `print` takes a string; write `print f"{x}"`.
- A script in `tests/` puts all its statements in `proc main() { … }`; `xsht test` rejects top-level statements there.
- Ignored results need `let _ =`.
- `xsht check DIR` checks types, `xsht test PATH` runs one test file, `xsh FILE` runs a script.

## Commands

| Command | What it proves |
| --- | --- |
| `make check` | ledger, types and native tests |
| `make pure` | no module under `src` reaches a forbidden import (static audit only) |
| `make interop`, `make differential` | storage, parser and values against SQLite |
| `make controls`, `make conformance` | the reference adapter and the runner reject wrong results |
| `sh dev/conformance/pack.sh reference NAME` | a pack in `tests/packs` is right, according to SQLite |
| `make score` | how many records the engine passes in the smoke corpus and the packs |
| `make ratchet` | no file scores below `conformance/native.tsv` |

The score is a progress signal over 19 corpus files and the packs. It is not gate C6, which needs every required case in the frozen scope. Expected failures in the corpus are listed in `conformance/expected_errors.tsv`, each with the exact error; nothing else may be excused.

## Evidence

`conformance/units.tsv` preserves landed and accepted rows. Ticket state is not
conformance acceptance; historical evidence must not be rewritten as a closure.

## Performance phase (locked until C6)

No speed target, microbenchmark campaign, allocation tuning, code-size tuning or performance ratchet before 100% admitted correctness. Resource exhaustion guards, memory safety, bounded streaming where required, durability and termination are semantic gates, not premature tuning.

After C6 use a single pinned qualified baseline, fixed workload manifests and reproducible setup. Measure equal work: prepared vs unprepared, point/range scan, join/group, batch inserts, transaction commit/checkpoint, cold/warm reads, FTS if admitted, realistic replay. Same schema, data, result digest, cache mode, sync and journal policies, fsync counts, host and storage. Separate runtime startup from steady-state; measure source/packaged bytes and marginal runtime footprint honestly. Compare interleaved paired trials (at least seven, more near noise); record raw samples, median/tails, CPU/RSS/IO/allocations if available. Busy/noisy runs inconclusive. Rank profile evidence, one change per experiment, reject correctness or durability regressions, revert changes lacking repeatable value. No benchmark-specific shortcuts, less durable settings, dropped work, or silently smaller fixtures.
