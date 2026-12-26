# Unsafe non-durable operating profile

Durable behavior is the default for every connection: a default file connection
uses the DELETE or WAL rollback journal and `synchronous=FULL`, and every default
connection continues to be covered by the crash-consistency campaigns. Two
PRAGMA settings that real consumers use on transient or auxiliary databases,
`journal_mode=OFF` and `synchronous=OFF`, are accepted only through an explicit
named opt-in profile. Without that profile both fail closed before any change.

## Opt-in API

`src/contracts/connection.xsh` defines:

- `DurabilityProfile { Durable, UnsafeNonDurable }`
- `durability_text(profile) -> "durable" | "unsafe"`

The profile is carried on the logical connection in the encoded pragma settings
(`pragma.Settings.durability`, encoded under the `du=` key in `connection.pragmas`)
and can be read with `pragma.durability_of(connection)`.

Entry points:

- `file.open(path, mode, limits, profile = .Durable)` opens a file connection with
  the requested profile. Every existing three-argument call stays durable.
- `engine.open_memory(mode, limits, profile = .Durable)` records the profile for an
  in-memory connection; memory connections have no file durability contract and
  keep SQLite's behavior.
- `src/cli/main.xsh` accepts an optional fifth `open` protocol field `unsafe` or
  `durable`. When the field is present the successful `open` response includes the
  receipt line `receipt	durability=unsafe` or `receipt	durability=durable` before
  `end`. Four-field `open` lines keep the existing response and default to durable.

## Fail-closed refusals without the profile

On a file connection opened with the default `Durable` profile:

- `PRAGMA journal_mode = OFF` returns
  `Unsupported(feature: "journal mode", message: "unsupported: journal mode OFF requires the unsafe non-durable connection profile (PRAGMA journal_mode = OFF)")`.
- `PRAGMA synchronous = OFF` (and numeric `synchronous = 0`, which selects the same
  level) returns
  `Unsupported(feature: "synchronous OFF", message: "unsupported: PRAGMA synchronous = OFF requires the unsafe non-durable connection profile")`.

Both refusals happen before any persistent change; the connection keeps its journal
mode and synchronous level. Other journal modes SQLite has but the engine does not
support (`TRUNCATE`, `PERSIST`, `MEMORY`) stay refused as `Unsupported` with feature
`journal mode`. `:memory:` connections keep accepting `journal_mode=OFF` and
`synchronous=OFF` because they have no file journal or file durability state, and
`tests/api/pragma_reference.xsh` continues to compare them against SQLite.

## What the opt-in profile enables

Under `UnsafeNonDurable`:

- `PRAGMA journal_mode = OFF` returns `off`. Commits use
  `journal.commit_no_journal` (`src/io/journal.xsh`): after validating limits,
  format, snapshot and the live base generation, the commit writes the snapshot's
  overlay pages directly to the database handle in page order with page 1's change
  counter advanced, resizes the file to the snapshot page count, and syncs the
  database unless `synchronous=OFF` (plus the database directory for
  `synchronous=EXTRA`). No `-journal` file is created at any point. Switching from
  WAL to `OFF` still checkpoints and removes the WAL and wal-index sidecars through
  `leave_wal`; switching from DELETE to `OFF` changes only connection state.
- Inside an explicit transaction in `OFF` mode, write statements reach the database
  file immediately through the no-journal commit path. `ROLLBACK` and rollback to a
  savepoint end the transaction without restoring the snapshot, matching SQLite's
  documented undefined rollback behavior for `journal_mode=OFF`; there is no
  rollback journal to restore from.
- `PRAGMA synchronous = OFF` returns `0` and skips syncs. In DELETE mode the
  rollback journal is still written and deleted, and WAL frames are still written,
  but no `xSync` or directory sync is issued; in `OFF` journal mode database syncs
  are skipped as well.
- `synchronous=NORMAL`, `FULL` and `EXTRA` remain available under the opt-in
  profile; they keep their durable sync behavior in DELETE and WAL modes and sync
  direct commits in `OFF` mode.
- Switching back to `DELETE` or `WAL` under the opt-in profile restores the durable
  journal paths.

## What is guaranteed and what is not

Still guaranteed under the opt-in profile:

- SQL parsing, planning, result values, changes and last insert rowid semantics.
- Constraint and foreign-key checks, including deferred checks at commit.
- Validation before mutation: unsupported statements and unsupported modes fail
  closed, page format, snapshot shape and limits are validated, and a stale base
  generation is refused with `BusySnapshot` before any page is written.
- SQLite lock bytes are still taken and released through the connection handle,
  and completed commits are readable by SQLite with `PRAGMA integrity_check == ok`.
- Durable connections are unaffected and keep their crash-consistency guarantees.

Not guaranteed under the opt-in profile:

- Atomic commit or crash consistency. A crash, process kill, I/O error or short
  write during a no-journal commit or mid-transaction write can leave a partially
  written, torn or inconsistent database file; there is no journal or WAL to
  recover from and no "last acknowledged commit" boundary.
- Rollback or savepoint rollback restoring a previous state after a write in `OFF`
  mode.
- Durability of acknowledged commits across power loss or filesystem failure when
  `synchronous=OFF` skips syncs, or when `journal_mode=OFF` commits are interrupted
  before their pages reach storage.
- Isolation from concurrent readers: pages written directly to the database file
  in `OFF` mode can be observed by another connection before a transaction ends.
- Recovery of a hot rollback journal or WAL for a database in `OFF` mode; no such
  journal is created by the engine.

## Acceptance versus crash-consistency qualification

Accepting `journal_mode=OFF` and `synchronous=OFF` is an API and compatibility
contract for transient or auxiliary databases, not a durability claim. Crash
consistency qualification requires every acknowledged transaction to be
all-or-nothing across injected crashes at every operation, hot-journal and WAL
recovery to restore the last durable commit, and torn writes or partial commits to
be impossible. The unsafe profile explicitly waives those properties.

The crash-consistency campaigns (`tests/fault/campaign.xsh`,
`tests/fault/wal_campaign.xsh`) and the journal/WAL crash suites open file
connections through the default `file.open(path, mode, limits)` signature, which is
always `Durable`, so they cannot enter the `OFF` or `synchronous=OFF` paths without
an explicit profile argument. The no-journal commit itself refuses to run for any
profile other than `UnsafeNonDurable`, so even a direct journal caller cannot
bypass the profile. Qualification receipts record the durability profile that ran
using the same text as CLI receipts: `durability=durable` for every
crash-consistency receipt; an unsafe run is labelled `durability=unsafe` and is
excluded from crash-consistency evidence and from C6 crash-consistency
qualification.

`tests/api/unsafe_mode_reference.xsh` compares the profile contract against SQLite
3.54.1: default refusal of both settings, the opt-in returning `off` with no
`-journal` file, rollback not restoring after a write in `OFF` mode,
`synchronous=OFF` accepted only under opt-in, direct no-journal commit profile and
sync checks on the fault model, CLI receipt output and a negative control.
Durable defaults remain exercised by `tests/api/file_reference.xsh`,
`tests/api/wal_file_reference.xsh`, `tests/fault/campaign.xsh` and
`tests/fault/wal_campaign.xsh`.

## Limits

- Only `OFF` and `synchronous=OFF` are admitted by the profile; `TRUNCATE`,
  `PERSIST` and `MEMORY` journal modes remain unsupported.
- Changing into `OFF` mode inside an open transaction is refused with an SQL error
  because the journal mode cannot be changed during a transaction.
- Savepoint rollback in `OFF` mode does not restore previous pages; rollback
  atomicity is absent in that profile.
- A failure after the first page write of a no-journal commit leaves the database
  as written up to that point; the returned error is reported but no restoration is
  attempted.
