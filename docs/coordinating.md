# Coordinating the campaign

One coordinator, at most six workers, one writer per file. The coordinator alone changes `main`, `src/contracts`, `conformance/`, `Makefile`, `dev/` tooling, pins and `docs/`, except where a ticket gives a path to its worker. Workers follow [hillclimb.md](hillclimb.md).

## Loop

Use [typed tickets](../work/tickets/) as the only open-work source. Review
prerequisites, owner holds and existing reservations before dispatch; tickets
are not cross-machine locks. Give workers the ticket and [hillclimb](hillclimb.md).
Review the diff, run the ticket's named checks and the score ratchet as applicable,
and retain the conformance ledgers and receipts as evidence. No task may release
an owner hold by changing a ticket.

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

`make setup` downloads and verifies the pinned tools, corpus and SQLite source. `dev/scope.sh XSQL-N BASE` checks the ticket scope at BASE and also needs the file `info/private-names` in the common Git directory, one extended regular expression per line, listing private repository names. It is never committed; without it nothing can land.

## Limits of authority

Merging in laputa-systems/xsh, releases, deployment, changes in consumer repositories and any use on real data need the owner. So do scope reductions. A host nobody ran on is unqualified, whatever other hosts show.
