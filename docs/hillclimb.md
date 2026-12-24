# Working on a unit

Work is split into units. Each unit has a row in `conformance/units.tsv` (dependencies, state, files, check) and a section in `conformance/briefs.md` (what to build). This page is the procedure for one worker on one unit. The coordinator's side is in [coordinating.md](coordinating.md).

## Loop

1. `make next` lists units whose dependencies have landed. Take one marked `free`, or the one the coordinator gave you.
2. `make claim UNIT=<id>` creates `origin/hill/<id>` and a worktree in `.work/wt/<id>`. If it says the unit is claimed, choose another. Work only in that worktree. Before the first commit, run `make setup` there if `.work/tools` is missing.
3. `make brief UNIT=<id>`. Read the brief, the contracts it uses in `src/contracts`, and one landed module with its tests as a model: `src/storage/tree` with `tests/storage/tree/reference.xsh`.
4. Write the reference script first and see it fail for the right reason. Then write the smallest code that makes one more case pass. Repeat.
5. `make unit UNIT=<id>` runs the native tests, the purity audit and the unit's own check. It must pass before every push.
6. Commit small steps and push to `hill/<id>`. Never push to `main`, never force-push.
7. Before reporting, merge `origin/main` into your branch, run `make unit` again, then `sh dev/scope.sh <id>`.
8. Report: commit, commands with exit codes, comparison counts, what is refused as unsupported, what is still wrong. End with `ACCEPTANCE: met` or `ACCEPTANCE: not met` and the reason. An honest "not met" is useful; a false "met" costs a full review.

## Rules

- Change only the paths under "Write only". If you need another file changed, such as a contract, stop and say exactly what and why.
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
| `make unit UNIT=id` | the unit's check, on top of `check` and `pure` |
| `make check` | ledger, types and native tests |
| `make pure` | no module under `src` reaches a forbidden import (static audit only) |
| `make interop`, `make differential` | storage, parser and values against SQLite |
| `make controls`, `make conformance` | the reference adapter and the runner reject wrong results |
| `sh dev/conformance/pack.sh reference NAME` | a pack in `tests/packs` is right, according to SQLite |
| `make score` | how many records the engine passes in the smoke corpus and the packs |
| `make ratchet` | no file scores below `conformance/native.tsv` |

The score is a progress signal over 19 corpus files and the packs. It is not gate C6, which needs every required case in the frozen scope. Expected failures in the corpus are listed in `conformance/expected_errors.tsv`, each with the exact error; nothing else may be excused.

## States

- `pending`: not started. `active`: a worker has it. `blocked`: needs something named in the brief or the roadmap.
- `landed`: on main, its check passed on macOS arm64. Dependents may start.
- `accepted`: also passed on every required host with the pinned tools. No unit is accepted yet.

## Performance phase (locked until C6)

No speed target, microbenchmark campaign, allocation tuning, code-size tuning or performance ratchet before 100% admitted correctness. Resource exhaustion guards, memory safety, bounded streaming where required, durability and termination are semantic gates, not premature tuning.

After C6 use a single pinned qualified baseline, fixed workload manifests and reproducible setup. Measure equal work: prepared vs unprepared, point/range scan, join/group, batch inserts, transaction commit/checkpoint, cold/warm reads, FTS if admitted, realistic replay. Same schema, data, result digest, cache mode, sync and journal policies, fsync counts, host and storage. Separate runtime startup from steady-state; measure source/packaged bytes and marginal runtime footprint honestly. Compare interleaved paired trials (at least seven, more near noise); record raw samples, median/tails, CPU/RSS/IO/allocations if available. Busy/noisy runs inconclusive. Rank profile evidence, one change per experiment, reject correctness or durability regressions, revert changes lacking repeatable value. No benchmark-specific shortcuts, less durable settings, dropped work, or silently smaller fixtures.
