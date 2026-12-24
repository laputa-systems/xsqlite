# Coordinating the campaign

One coordinator, at most six workers, one writer per file. The coordinator alone changes `main`, `src/contracts`, `conformance/`, `Makefile`, `dev/` tooling, pins and `docs/`, except where a unit's row gives a path to its worker. Workers follow [hillclimb.md](hillclimb.md).

## Loop

1. `make status` and `make next`. Compare the active units with the branches under `origin/hill/` and with running workers. An active unit with no worker is resumed on its branch, not restarted.
2. Fill free slots from `make next`. Prefer the path to a first score, in this order: space, expr, table-write, index-write, catalog, ddl-create, insert, select-core, driver, engine. Fill the other slots with packs, functions and operators, which nothing blocks.
3. Claim the unit, set its state to `active` in `conformance/units.tsv`, commit and push that, then start the worker. Give it the output of `make brief UNIT=<id>`, the worktree path and docs/hillclimb.md. Nothing else is needed.
4. When a worker reports, review it (below). Then run `make land UNIT=<id>`. It merges in a scratch worktree, checks scope, runs the unit and the score ratchet on the merged tree, marks the unit landed and pushes main. If any step fails, main does not change.
5. After each landing, update Status in the [roadmap](roadmap.md) if a claim there changed, retire the worktree and dispatch again.
6. After every fifth landing, and at each gate, run `make check pure controls conformance interop differential score`.

A unit that turns out too large is split: add rows and briefs, commit, then dispatch. If two attempts by a cheap worker fail for the same reason, give the unit to a stronger one with both reports.

## Review

Read the whole diff. A passing check is not enough, because the worker wrote it. Look for:

- a reference script that compares nothing, compares the engine with itself, skips mismatches or reduces values to text;
- expected output copied from the engine instead of SQLite;
- code that recognizes a test's input;
- `Unsupported` or errors turned into empty results;
- writes before validation, unbounded loops or reads, ignored errors;
- a second copy of something that exists.

Then try three inputs of your own against SQLite. For storage units, also run SQLite's integrity_check on a file the worker's script did not produce.

## Units that need strong workers

locks, vfs, pager, rollback, wal-read, wal-write, fault-model, crash and file-handle: a mistake here loses data and tests can miss it. Also expr, engine, conflicts and op-window, where the rules are subtle. Everything else suits cheap workers.

## Setup on a new machine

`make setup` downloads and verifies the pinned tools, corpus and SQLite source. `dev/scope.sh` also needs the file `info/private-names` in the common Git directory, one extended regular expression per line, listing private repository names. It is never committed; without it nothing can land.

## Limits of authority

Merging in laputa-systems/xsh, releases, deployment, changes in consumer repositories and any use on real data need the owner. So do scope reductions. A host nobody ran on is unqualified, whatever other hosts show.
