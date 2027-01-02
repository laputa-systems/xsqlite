# xsqlite roadmap

## Results and open work

The frozen scope, cases, baselines and qualification receipts in `conformance/`
are evidence, not a work queue. C6 remains closed: the full frozen-engine run
has 12 host timeouts. See [qualification](qualification.md) for the measurements,
receipt keys and procedures. Historical implementation results remain available
in Git at `3e1c0c8e8bac0175817bd4cc8f048344056bf769`.

Recorded implementation results (not exact-head qualification):

- The frozen inventory covers 392 features, with 255 required features mapped
  to tests and zero scope blockers; `conformance/freeze.xsh` checks the mapping.
- SQL execution covers SELECT, DML, DDL, transactions, FTS5, JSON and other
  admitted semantics. The SQLite-oracle references and packs record the
  comparisons; `conformance/native.tsv` is a historical ratchet, not C6 proof.
- File connections implement rollback-journal and WAL reads, commits and
  checkpoints. `tests/api/wal_file_reference.xsh` records cross-tool cases;
  the fault campaigns distinguish process death from device persistence.
- Four public consumer scripts completed strict replay with 280 comparisons;
  `dev/replay/run.xsh --strict` rejects unsupported or missing work.
- The last frozen-engine run recorded 22/22 packs per host and all 622 corpus
  rows per host, including the verified empty oracle file; 12 timed-out rows
  keep C6 closed. The receipt keys and all host results are in
  [qualification](qualification.md).

Open outcomes, dependencies and holds are in [typed tickets](../work/tickets/).
The frozen-engine owner decision is [XSQL-5](../work/tickets/XSQL-5.json);
qualification is [XSQL-1](../work/tickets/XSQL-1.json). Production use needs the
owner's approval.

On 2027-01-02 the owner authorized a scoped engine unfreeze for XSQL-5 (remaining
qualification timeouts), XSQL-7 (deferred foreign-key semantics) and XSQL-9
(auto-vacuum and integrity semantics) only, recorded in
[the engine-freeze decision](../work/decisions/xsql-5-engine-freeze.json); the
engine stays frozen outside that scope. After those resolve, refreeze the engine
and re-qualify on the current head with the updated XSH pin before C6.

## Mission

Build a small embedded SQLite-compatible engine entirely in XSH. The strategic win is a database implemented in the language it serves, not reproducing Turso or shrinking SQLite at any cost. Native XSH library is the product; a thin xsqlite CLI is the test/inspection surface. SQLite-compatible file format is non-negotiable for supported files, with bidirectional interop and no private extension. Match deployed fleet semantics, not all SQLite features. Preserve ordinary SQLite dynamic storage classes and affinity even where the preferred typed application interface uses STRICT tables. Do not conflate typed records with SQLite semantics.

## Scope to freeze at C0

Required: ordinary rowid tables, INTEGER PRIMARY KEY aliases, STRICT, schema/catalog, five SQLite value classes, signed 64-bit ints, IEEE doubles, NULL/three-valued logic, affinity/coercion, BINARY/NOCASE/RTRIM collations, constraints and foreign keys, indexes incl. unique/composite, transactions/savepoints, rollback journal then WAL, prepared bindings, SELECT/joins/subqueries/grouping/aggregates/order/limit, DDL/DML, UPSERT/RETURNING, CTEs incl. recursive and window functions for admitted usages, explicit transaction and resource lifetimes. Inventory migrations, PRAGMAs, JSON, triggers, WITHOUT ROWID, generated/expression/partial indexes, FTS5 and virtual tables; required if the fleet needs them, otherwise classify conditional with reason and explicit refusal. FTS5 eventually desirable; a token search that is not FTS5 must never be called compatible. Initial supported encodings/page sizes and journal modes recorded explicitly; SQLite file format compatibility does not mean every database file is supported.

Exclude PostgreSQL protocol/dialect, replication/sync, CDC, serverless, distributed SQL, vector search, MVCC/multiple simultaneous writers, encryption, loadable extensions, external bindings, SQLite C ABI, Windows, custom storage format. Support SQLite's one-writer concurrency with reader isolation and lock semantics; cross-process interop when supported modes are admitted, not a promise of multiple writers. Refuse unrecognized DB features, unsafe journal modes, unsupported collation/schema constructs and writable opens on unsupported files before persistent changes. No production use even when a subset works.

## References and donor strategy

See [pins](../sources.lock.json). SQLite 3.54.1 is the product reference because it is the version XSH bundles and the fleet runs. SQLite 3.50.4 is secondary corpus evidence and the Turso compatibility target observed at planning. The product has one reference version and no legacy version modes. Pin archives/build inputs/checksums before use. SQLite C source, file format, VFS, tests and docs define behavior; check public-domain provenance per file. Turso MIT source at pinned fleet fork is a selective donor for record/page codecs, B-tree algorithms, parser/planner, VDBE semantics, and deterministic simulation, not its architecture or dependency graph. Inspect exact source paths and licensing before porting. No bulk mechanical translation. Public sqllogictest, SQLite Tcl tests with audited adapter applicability, independently generated fixtures, and Turso differential/simulator patterns. TH3 is not public: never claim upstream equivalent coverage. See [qualification](qualification.md).

## Architecture / shared contracts

One XSH module tree. SQL input -> tokenizer/parser -> AST -> name/affinity/nullability analysis -> compact plan -> iterator execution -> catalog/B-tree -> pager/journal/VFS. Start with a deliberately simple plan interpreter rather than a second general VM/JIT. Use a single value representation with byte-exact BLOBs and SQL-specific comparison/NULL rules, one schema model, one binding API, one pager, one transaction state machine. Keep rowid/index ordering and record serialization centralized. Page IDs and offsets validated; no implicit global connection, hidden writes, unbounded allocation from disk metadata, or unsafe string conversion. Native engine cannot call sqlite even for schema discovery. In-memory and disk backends share SQL semantics; a fixture backend may exist only for isolated tests. Generic byte buffers, positioned IO, fsync, locks, monotonic clocks and cancellation must use existing XSH primitives or small general-purpose upstream fixes, not an engine escape hatch.

XSH cannot enforce unique ownership of a handle stored in a record: a copy aliases it. So write authority is never read from a value. A commit takes it from the lock handle and then compares the snapshot's base generation with the file, which makes a stale connection or snapshot fail instead of committing. Rows are pulled from a stream over one snapshot; only operators that need all input, such as sorting, buffer, within a limit.

Library boundary: open/close, prepare/bind, step/rows, execute, transaction/savepoint, errors incl. relevant SQLite primary/extended categories; connection-local schema and limits. C0 freezes actual names/types only after xsht API inspection. No arbitrary SQL string interpolation for user data. Typed SQL/record mapping/migrations ship independently against today's SQLite in Tier 1; xsqlite exports one thin adapter against that contract once available, never invents a competing ORM or blocks Tier 1. Checker-side static schema analysis stays out of runtime when possible.

## Parallel lanes (max six plus coordinator)

| Lane | Exclusive modules | First proof |
|---|---|---|
| A frontend | src/sql | tokenizer/parser AST, unsupported vs syntax errors |
| B semantics/execution | src/rel | typed value/affinity/comparison and in-memory SELECT |
| C format/tree | src/storage | independent read-only pages/records and upstream-created DB |
| D durability | src/io | deterministic positioned-I/O/fault model, locks, pager, journals |
| E catalog/product | src/catalog, src/api, src/cli | schema validation, binding/CLI, fixture consumer |
| F independent verification | tests, dev | oracle adapter, controls, cases, held-outs, crash tests |

Coordinator owns shared src/contracts, Makefile, pins, Buildlib, conformance evidence, CI and integration. Worker tests may live under its module or a uniquely assigned test path. F is not a second engine writer. Cross-module transactions integrate using tiny vertical slices; no private copies of shared concepts.

## Integration gates (not serial dispatch barriers)

| Gate | Exit evidence |
|---|---|
| C0 admission | Inventory pinned usr/xfx, niceforge, autoresearch, Laputa, boxes, stats, tinysentry and any SQLite consumers; static SQL/DDL plus synthetic dynamic traces, exact schema/features/options, versions, no secrets. Freeze manifest/dispositions and denominators, tool pins, actual XSH API probes (bytes/offsets/lock/fsync), isolated reference build, native driver guard, one runnable failing-first differential. Establish actual source paths, licenses and provenance; no missing primitives concealed. |
| C1 read-only | Upstream creates representative DBs (admitted page sizes, rowid/index layouts, overflow/freelist, schema). xsqlite independently reads and validates rows, handles malformed/truncated pages without OOM/loops, never writes on read-only open. |
| C2 relational | In-memory interpreter covers admitted expressions/SELECT/joins/aggregate/subquery semantics, binding/result classes, NULL, collations, errors; independent sqllogictest and SQLite differential. |
| C3 writable lifecycle | New DB, schema/DML/indexes/constraints, page split/merge/overflow/freelist, transactional DDL, migrations and mutations; upstream integrity_check and bidirectional reopen. Rollback journal and crash safety before any persistent writable milestone is claimed; fixture-only writes earlier. |
| C4 durability | WAL read/write/checkpoint/recovery, reader/writer locks, busy, stale snapshots, savepoints, commit/rollback, interrupted recovery, ENOSPC/EIO, short IO, reordered/lost unsynced writes, torn sectors under declared fault model; reproducible seed and minimized trace. Cross-tool alternating and concurrent supported modes; only claim exact tested durability model. |
| C5 feature completion | All frozen workload SQL and file capabilities (incl. required FTS5/JSON/triggers/etc), typed backend adapter where contract exists or neutral API contract tests, required consumer replays on scratch data. No new feature denominator by omission; no undocumented unsupported features. |
| C6 correctness admission | 100% required cases and capability rows native-pass; zero known required debt, all controls reject cheating, independent holdouts, full sweeps, crash campaign, offline rebuild, native Linux amd64/arm64 musl and macOS arm64 qualification or explicit pending (no complete claim until all required hosts qualify). Hard prerequisites measured as integrated capabilities, not landed subsystems: wal-engine (WAL-mode file databases through the SQL engine), wal-crash (end-to-end WAL crash recovery) and replay-full (all public consumer replays pass with zero unsupported classes). Qualification measures the exact integrated revision fresh on each host; historical ratchet scores are recorded separately and never stand in for the exact-head measurement. No performance gate yet. |
| P0 baseline | Only after C6: pin qualified pre-optimization revision; paired SQLite and xsqlite workload baseline, wall/CPU p50/p95, throughput, memory, allocations, IO/syscalls, total distribution and marginal code bytes. Document provisional targets after measurements. |
| P1 hillclimb | Rank bottlenecks; one hypothesis per commit, interleave paired trials on quiet host, verify identical data/durability/SQL behavior. Optimize data layouts, page cache, planner and XSH generic kernels based on evidence, not speculative rewrites. Maintain correctness ratchets and full replay. |
| P2 adoption readiness | Product packaging/static runtime boundary, no SQLite runtime dependency in engine (distinct from interpreter's bundled optional module), resource envelope, operational backup/restore/upgrade/rollback drill, three proposed real consumer candidates on copied data. No default switch; separate approval. |

Completion refers only to the frozen admitted contract, not all SQLite. Amend scope only with explicit reason, coordinator review and recalculated denominator; an essential workload cannot be excluded to turn the score green. New discoveries become explicit debt. No benchmark or optimization work before C6 (correctness resource limits and termination still mandatory).

## Dispatch

Workers follow [hillclimb](hillclimb.md); the coordinator follows
[coordination](coordinating.md). Consult [tickets](../work/tickets/) for work.
