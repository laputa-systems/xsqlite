# Unit briefs

One section per open unit. `make brief UNIT=id` prints it with its files and check. The rules every worker follows are in docs/hillclimb.md.

"Reference script" below means: an XSH script that builds its own synthetic databases or inputs, runs the native code and SQLite 3.54.1 (XSH's sqlite module, allowed in tests only) on the same input, compares type and value exactly, prints how many comparisons it made, fails on zero comparisons or any mismatch, and shows once that a deliberately wrong expectation is caught. Its statements are inside `proc main()`. It uses fixed random seeds and finishes within two minutes.

## catalog

Load the schema of a database SQLite created and read any ordinary table by name as typed rows.

- `load(snapshot, limits)` returns `schema.Schema`: parse each sqlite_schema row, resolve affinity, collation, INTEGER PRIMARY KEY alias, key parts, automatic indexes, WITHOUT ROWID key order.
- A row reader streams `schema.Row`: rowid alias filled in, short records padded with column defaults, integers in REAL columns returned as reals.
- A broken schema gives Corrupt. An unsupported object fails only when it is used.
- Compare with PRAGMA table_xinfo, index_list, index_xinfo and SELECT over your own schemas, dev/inventory/replay/*.sql, altered tables and 200 generated CREATE TABLE statements.

## census-traces

Trace the SQL each public consumer in dev/inventory really runs, on synthetic data in clones under .work/tmp/src, and record the page size, encoding and journal mode of the databases it creates. Never open a database you did not create. Never name a private repository. Record a reason for each consumer not traced.

## census-run

In dev/inventory/runtime.tsv only consumers marked `traced` ran their own storage code. The ones marked `replayed` had their SQL typed in from source, which cannot find SQL built at run time. Turn as many as possible into real traces: install each project's dependencies in a clone under .work/tmp, run its own tests or storage code on synthetic data, and capture the SQL. Where that stays impossible, write why. Then correct the dispositions that dev/inventory/README.md lists as wrong: a feature a consumer needs in production is required.

## census-private

Needs the owner or an agent the owner trusts with the private repositories. Repeat census-traces for the private consumers. Results go only to the private census repository. In this repository change only feature dispositions and totals, without names.

## scope-freeze

Set a final disposition for every row of conformance/cases.tsv and every feature in dev/inventory/features.tsv, then list every required feature with the pack or corpus file that tests it. A required feature without a test blocks the freeze. Record the denominator in docs/roadmap.md. The private census is finished and its results live only in the private census repository; the public inventories carry only dispositions, totals and unlisted_use flags. Extend conformance/suites.tsv (or add a conformance file covered by the owns) with the required-feature-to-test mapping: for every feature marked required, name the pack (tests/packs/<name>.test) or corpus/reference file that tests it, and name each required feature that has no test as a blocker instead of inventing a coverage claim. Record the frozen denominator in the roadmap Status: the sqllogictest cases (622 files: 618 required, 4 conditional), the packs, the suites, and the feature counts (required/conditional/excluded), each traceable to the file that lists it. Check: make conformance.

## file-handle

Work in laputa-systems/xsh on branch feat/fs-range-locks. XSH needs one open-file handle with positioned read and write, size, identity, resize, sync and byte-range locks, all on one descriptor. The owner has approved opening the pull request once the branch passes its gate. Merging it is the owner's decision. Afterwards build the exact xsh/xsht pair, update tools.toml digests and extend dev/probes to use the handle, including a run on Linux.

## shared-map

The owner approved this XSH addition on 2026-12-25: a generic scoped shared-memory mapping in XSH, with no SQLite-specific machinery. Bring it upstream to xsh as a branch and pull request for the owner's go (never merge xsh without that go), then pin the new pair as in file-handle and rerun dev/shm/run.sh on macOS and Linux.

The XSH primitive maps a length of an open writable file shared across processes. It offers bounded byte reads and writes, aligned 32-bit atomic loads and stores with an explicit memory ordering, a memory barrier, and deterministic lifetime: closing or dropping the map unmaps it, and later use fails typed instead of touching an unmapped region. Accesses and alignment are checked against the mapped length and fail typed, never fault. Mapping past the file's current size fails typed, and truncating the file through the same process below a live map fails typed. Truncation by another process is an explicit safety contract, not something bounds checks can catch: a raced access kills the process with SIGBUS, so the contract says the caller holds the lock that serializes truncation (SQLite's -shm dead-man switch and read locks) and a test records the fault as evidence.

## linux

Make every current check run on Linux musl, amd64 and arm64, in a container from a pinned image digest, using the pinned tools for that target. Provide dev/linux/run.sh: it runs `make check`, `make interop`, `make differential`, `make controls` and `make conformance` and writes a receipt with architecture, libc, kernel, tool digests and results. A missing container runtime is reported as "not run", with a nonzero exit. An emulated run is labelled emulated.

## packs-query

Write SQL packs in sqllogictest format under tests/packs, one file per name in the check. They are the native score, so write them from the SQLite documentation and dev/inventory/features.tsv, never from the engine's behavior.

- At least 25 queries per pack; aim for 80. No skipif, onlyif or halt.
- Give every column a type letter and also select typeof(...) wherever the storage class matters, because rendering hides it.
- Cover NULLs, empty tables, duplicates, mixed storage classes, collations, large integers and the error cases (`statement error`).
- Use ORDER BY, or rowsort when SQL leaves the order open.
- One behavior per record, so a failure names its cause.

query_select: projection, aliases, WHERE, DISTINCT, ORDER BY with NULLS and COLLATE, LIMIT, OFFSET. query_join: inner, left, right, full, cross, natural, USING, self joins, index use must not change results. query_aggregate: GROUP BY, HAVING, DISTINCT aggregates, bare columns with min and max, empty groups. query_subquery: scalar, EXISTS, IN, correlated, in FROM. query_compound: UNION, UNION ALL, INTERSECT, EXCEPT and their collations. query_cte: ordinary, several, recursive with LIMIT. query_window: row_number, rank, lead, lag, sums over frames, named windows.

## packs-write

Same pack rules as packs-query. After each change, select the whole table to show the result. write_insert: VALUES, DEFAULT, INSERT SELECT, rowid choice, AUTOINCREMENT, last_insert_rowid, changes. write_update_delete: self-referencing updates, UPDATE FROM, primary key changes, RETURNING. write_constraints: NOT NULL, CHECK, UNIQUE, STRICT, affinity on store. write_conflict: OR IGNORE, OR REPLACE, OR ABORT, OR FAIL, OR ROLLBACK, ON CONFLICT DO NOTHING and DO UPDATE with excluded. write_foreign_key: PRAGMA foreign_keys on and off, cascade, set null, deferred, self reference. write_trigger: BEFORE and AFTER, WHEN, NEW and OLD, UPDATE OF, RAISE(ABORT) and RAISE(IGNORE), nested triggers.

## packs-schema

Same pack rules as packs-query. schema_create: every column constraint, expression, partial and unique indexes, views, WITHOUT ROWID, STRICT, CREATE TABLE AS, reading sqlite_schema. schema_alter_drop: rename table and column, add and drop column, drop table, index, view and trigger, and views or triggers that depend on them. schema_transaction: BEGIN, COMMIT, ROLLBACK, nested savepoints, rolled-back DDL, errors inside a transaction. schema_pragma: only the pragmas marked required in dev/inventory/features.tsv, those that work on an in-memory database.

## packs-functions

Same pack rules as packs-query. Cover every function marked required in dev/inventory/features.tsv, each with NULL, wrong types, zero, negative, empty, Unicode and very large arguments, and wrong argument counts as errors. function_date uses fixed times only, never 'now'.

## packs-fts

Same pack rules as packs-query, for FTS5 with the unicode61 tokenizer. fts_match: terms, phrases, prefixes, AND, OR, NOT, NEAR, column filters, bm25 order with ties broken by rowid, UNINDEXED columns, remove_diacritics. fts_write: insert, update, delete, rebuild, external content if the census requires it.

## grammar-rest

Parse what the census requires and the parser still refuses: VACUUM and VACUUM INTO, plus an alias on a parenthesized join. Add the smallest syntax-tree variants. Keep refusing EXPLAIN, ATTACH, DETACH, ANALYZE and REINDEX by name. Extend tests/sql/differential.xsh with accepted, rejected and mutated forms.

## ordering

Two modules compare values: src/storage/codec/ordering.xsh and src/rel/value/compare.xsh. Keep one implementation of value and text comparison, and have the other call it. Keep the exported index comparison and its behavior. Watch the import direction: storage must not import anything that imports storage.

## space

Allocate and free pages on an immutable `page.Snapshot`, whose overlay holds changed pages. No file is written, so no lock or file handle is needed.

- `new_database(page_size)` returns a snapshot with a null path that holds a valid empty database.
- `put_page(snapshot, number, data)`, `allocate(snapshot)` returning `page.Allocated` (take from the freelist first, then grow, skip the lock-byte page), `free(snapshot, number)`.
- Keep the header right: page count, freelist trunk and count, change counter, schema cookie setter.
- Refuse auto-vacuum databases for writing with Unsupported. Respect limits.dirty_pages.
- Reference script: apply 2000 random allocations and frees, write the overlay to a scratch file at intervals, and require SQLite's PRAGMA integrity_check to report no freelist error (unused pages may be reported as never used). Also continue from databases SQLite left with a long freelist.

## table-write

Insert, replace and delete rows in a table b-tree on a snapshot: `insert(snapshot, root, rowid, record)`, `delete(snapshot, root, rowid)`, `create_root`, `clear`. Every call returns the next snapshot. The root page number never changes. Split and merge pages, write and free overflow chains.

Reference script: random inserts, replacements and deletes with small, large and overflowing records at page sizes 512, 4096 and 65536. Compare after every 100 operations with a sorted map in memory, write the database out, and require SQLite's PRAGMA integrity_check to say ok and its SELECT to return the same rows. The layout need not equal SQLite's.

## index-write

The same as table-write for index b-trees and WITHOUT ROWID tables: `insert(snapshot, root, keys, values)`, `delete(...)`, `create_root`, `clear`. Entries in interior pages are real entries and must be moved correctly on delete. Keys follow the KeyPart list, including DESC and collations. Same proof as table-write.

## integrity

Implement PRAGMA integrity_check, quick_check and foreign_key_check as a read-only walk: page graph, freelist, cell bounds, key order, index entries matching rows, NOT NULL, CHECK where expr is available, UNIQUE. Every page is reached at most once and the walk always ends. Compare with SQLite on good databases and on at least 200 single-byte corruptions: both must agree on ok or not ok. Message text may differ except for "ok".

## expr

Evaluate `ast.Expr` in `src/contracts/relation.xsh` terms: `evaluate(expr, env, functions, run_query) -> Result[relation.Operand, failure.DbError]`, where functions is a `relation.FunctionCaller` and run_query a `relation.QueryRunner`.

- Resolve names from the inner scope outward. "no such column: x" and "ambiguous column name: x" match SQLite. A double-quoted name with no matching column is a string.
- Use src/rel/value for arithmetic, comparison, affinity and casts. Do not copy it.
- Comparison affinity and collation come from both operands by SQLite's rules, also in IN, BETWEEN and CASE.
- Implement LIKE, GLOB, ESCAPE, IS TRUE and the JSON arrows (through functions). AND, OR, CASE and coalesce skip what SQLite skips.
- Reference script: at least 5000 random expressions over a table with every column affinity, plus every error message named above.

## fn-scalar

Implement every non-date, non-JSON scalar function marked required in dev/inventory/features.tsv as `call(name, args, facts)`, matching `relation.FunctionCaller`: abs, char, coalesce, hex, ifnull, instr, last_insert_rowid, changes, total_changes, length, lower, upper, min and max with two or more arguments, nullif, octet_length, quote, randomblob, replace, round, sqlite_version, substr, substring, trim, typeof, zeroblob and any others listed. Refuse unknown names by returning null. Compare every function over all storage classes and boundary arguments, at least 50 cases each. For randomblob compare type and length.

## fn-date

Implement date, time, datetime, julianday, unixepoch and strftime with their modifiers as `call(name, args, facts)`. 'now' uses facts.now_ms. Dates outside years 0000 to 9999 give NULL. Refuse 'localtime' and 'utc' with Unsupported unless the census requires them. Compare at least 5000 generated inputs, including leap days, month overflow, fractional seconds and malformed text.

## fn-json

Implement the JSON functions marked required in dev/inventory/features.tsv as `call(name, args, facts)`, the -> and ->> operators, the subtype rule that makes nested JSON calls embed instead of quote, and `each(text, path)` as a stream for json_each. Write the parser in XSH over bytes with a depth limit; XSH's json module loses number text and duplicate keys. Accept the JSON5 forms SQLite accepts, and report "malformed JSON" as it does. Compare at least 5000 generated documents and paths.

## fn-aggregate

Implement count, sum, total, avg, min, max, group_concat, string_agg, json_group_array and json_group_object as `start(name, arg_count)`, `step(state, args)`, `finish(state)` over an exported state enum. sum over integers fails with "integer overflow" as SQLite does; a real anywhere makes it real; empty input rules differ by function. Floating sums use SQLite's compensated algorithm. Compare at least 3000 random groups.

## op-sort

Two operators over `Stream[List[value.Value]]`: a stable sort by key columns with collation, direction and NULLS placement, and distinct. Both hold rows in memory up to limits.sort_rows and then fail with ResourceLimit. Include a top-N form for LIMIT that keeps only N rows. Compare order with SQLite on at least 200 random tables with ties.

## op-compound

UNION, UNION ALL, INTERSECT and EXCEPT over two row streams of equal width, with collations taken from the left side. UNION ALL streams; the others may hold rows up to limits.sort_rows. Compare with SQLite on random inputs with NULLs, 1 against 1.0, and case variants.

## op-window

Compute window functions over sorted partitions: row_number, rank, dense_rank, ntile, lag, lead, first_value, last_value, nth_value and every aggregate from fn-aggregate, for ROWS, RANGE and GROUPS frames with EXCLUDE. Hold one partition at a time, within limits.sort_rows. Compare at least 500 random frames.

## select-core

Run a SELECT over one table, a view, or no table, as a pulled `connection.Cursor`: `run_select(connection, select, parameters)`. Cover WHERE, output columns and their names, *, table.*, DISTINCT, ORDER BY by position, alias and expression, LIMIT, OFFSET, VALUES, and rowid names. Use a rowid seek for equality on the rowid; use indexes only if results stay the same. A plain scan must not hold all rows: prove it by reading ten rows of a large table and counting the pages read. Build the function dispatcher here. Refuse what later units add, by name.

Reference script: databases created by SQLite, at least 1000 random queries, compared in order when ordered.

## select-join

Add joins to src/rel/query: inner, cross, left, right, full, NATURAL, USING, comma joins, table-valued json_each, any nesting. Nested loops are enough. USING and NATURAL merge columns as SQLite does. At least 1000 random joins compared, including empty sides and NULL keys.

## select-group

Add GROUP BY, HAVING and aggregates, including FILTER, DISTINCT arguments, ORDER BY inside aggregates and bare columns, which take their value from the row that gave min or max. Reject misplaced aggregates with SQLite's messages. At least 1000 random queries.

## select-subquery

Add scalar subqueries, EXISTS, IN (SELECT), row values, and subqueries in FROM, correlated or not, through relation.QueryRunner. An uncorrelated subquery runs once per statement. Enforce limits.expression_depth. At least 1000 random queries.

## select-compound

Wire op-compound into src/rel/query with ORDER BY and LIMIT over the whole compound, column count errors as SQLite words them, and limits.compound_terms.

## select-cte

Add WITH, several CTEs, shadowing of tables, column lists, MATERIALIZED hints (accepted, no effect on results) and WITH RECURSIVE with UNION, UNION ALL, ORDER BY and LIMIT. An endless recursion must stop at a limit with a typed failure.

## select-window

Wire op-window into src/rel/query with named windows, windows over grouped queries and SQLite's errors for misplaced window functions.

## ddl-create

CREATE TABLE, TEMP refused by name unless the census requires it, CREATE TABLE AS once select-core allows it, CREATE INDEX (fill it from existing rows), CREATE VIEW and CREATE TRIGGER on a snapshot. Store the SQL text exactly as SQLite stores it. Create automatic indexes, sqlite_sequence for AUTOINCREMENT, and raise the schema cookie. Return the next snapshot and schema.

Reference script: write the snapshot to a scratch file; SQLite must accept it with integrity_check ok, the same sqlite_schema rows except rootpage, and working inserts.

## ddl-change

DROP TABLE, INDEX, VIEW and TRIGGER, and ALTER TABLE RENAME TO, RENAME COLUMN, ADD COLUMN and DROP COLUMN. Renames rewrite the stored SQL of dependent indexes, views and triggers as SQLite does. Same proof as ddl-create, with random sequences of changes.

## insert

INSERT with VALUES, DEFAULT VALUES and SELECT in src/rel/dml/insert.xsh: affinity, defaults, STRICT checks, NOT NULL, CHECK, UNIQUE and primary key errors with SQLite's exact messages and extended codes, rowid choice, AUTOINCREMENT, all indexes kept in step, WITHOUT ROWID, last_rowid and changes, RETURNING. A failed statement returns an error and leaves the caller's snapshot as it was. Conflict clauses are refused by name until the conflicts unit.

Reference script: random schemas and rows, written out and checked by SQLite's integrity_check and SELECT.

## driver

Speak the adapter protocol of dev/oracle/README.md in src/cli/main.xsh, so `dev/conformance/run.xsh --driver native` can talk to the engine. Support open, close and exec, several connections, bindings, and typed cells exactly as documented. At first run only SELECT without FROM through expr; everything else answers err with an "unsupported: FEATURE" message. Bound every input line. This makes the native score measurable, so keep it honest: no output that does not come from evaluation.

## engine

The statement engine: `src/api/engine.xsh` runs any parsed statement on a `connection.Connection` and returns `connection.Execution`. Wire SELECT, INSERT and DDL, autocommit, BEGIN, COMMIT, ROLLBACK, savepoints as retained snapshots, statement atomicity, bindings and `:memory:`. Refuse the rest by name. Connect it to src/cli. From here every landed unit should raise `make score`. Later units add their statement kinds through a small dispatch table, so keep that in one place.

## update-delete

UPDATE and DELETE with WHERE, UPDATE FROM, several assignments, row values, primary key and rowid changes, RETURNING, and index maintenance. Decide the affected rows before changing anything, so an update never sees its own changes. Wire both into the engine if the engine unit has landed; otherwise state in the report what must be wired.

## conflicts

OR IGNORE, OR REPLACE, OR ABORT, OR FAIL and OR ROLLBACK, the ON CONFLICT clauses inside constraints, and upsert with DO NOTHING, DO UPDATE, WHERE, excluded and several targets. Match SQLite's order of constraint checks and its choice of which rows REPLACE deletes.

## foreign-keys

Enforce foreign keys when PRAGMA foreign_keys is on: immediate and deferred checks, CASCADE, SET NULL, SET DEFAULT, RESTRICT, NO ACTION, self references, composite keys, parent key collation, and "foreign key mismatch". Refuse actions the census leaves conditional by name.

## triggers

BEFORE, AFTER and INSTEAD OF triggers for INSERT, UPDATE, UPDATE OF and DELETE, with WHEN, NEW, OLD, RAISE, changes() scoping and limits.trigger_depth. Recursive triggers stay off, as in SQLite's default.

## pragma

Every pragma marked required in dev/inventory/features.tsv, reading and setting, with the same result columns as SQLite. An unknown pragma does nothing in SQLite, which can hide a missing feature: fail with Unsupported for any pragma SQLite knows and the engine does not implement, and stay silent only for names SQLite does not know.

## fts-tokenizer

The unicode61 tokenizer over UTF-8 bytes: categories, case folding, remove_diacritics 0, 1 and 2, tokenchars and separators, token offsets. SQLite's own Unicode tables decide, not XSH's. Compare tokens with an fts5vocab table in SQLite for every assigned code point below U+30000 and for random text.

## fts-read

Read FTS5 shadow tables SQLite wrote: structure record, segment leaves, doclists, position lists, docsize and config. Run MATCH queries with phrases, prefixes, boolean operators, NEAR and column filters, and compute bm25 to the last bit. Compare at least 1000 random queries over tables with several segments.

## fts-write

Insert, update, delete, 'rebuild', 'optimize' and 'integrity-check' for FTS5 tables. SQLite must accept the result: its own FTS5 integrity-check passes and MATCH gives equal rows.

## fts-engine

Run FTS5 tables through the SQL engine over src/fts/: CREATE VIRTUAL TABLE ... USING fts5 (column lists with UNINDEXED, tokenize options and the unicode61 variants the packs use), INSERT, INSERT OR REPLACE / IGNORE, UPDATE, DELETE, SELECT from the virtual table with rowid, WHERE col MATCH '...' (terms, phrases, prefixes, AND/OR/NOT/NEAR, column filters, unicode61 case and diacritics), bm25() ordering, and the rowid joins the packs use. Values follow SQLite's FTS5 storage classes. Unsupported modules, options and commands fail closed by name. Both packs must pass against the native engine (sh dev/conformance/pack.sh both fts_match fts_write), and databases written by the engine must pass SQLite's FTS5 integrity-check with equal MATCH rows.

## auto-vacuum

Pointer-map pages for auto-incremental vacuum databases: PRAGMA auto_vacuum = FULL/INCREMENTAL on an empty database moves the schema to a pointer-map layout, page 1 and page 2 (the pointer map) match SQLite's format, page_count reports SQLite's count, incremental_vacuum frees pages, and SQLite's PRAGMA integrity_check accepts the files; the schema_pragma pack must pass for both the oracle and the native engine (sh dev/conformance/pack.sh both schema_pragma).

## journal-format

Pure encoding and decoding of the rollback journal: header, sector padding, page records, the checksum with its nonce, the super-journal name, and the rules that decide whether a journal is hot, finished or torn. No file access beyond the test. Compare with journals SQLite leaves when a process is killed inside a transaction, and with every truncation length of one such journal.

## wal-format

Pure encoding and decoding of the WAL: header, frames, cumulative checksums in both byte orders, salts, commit frames, and which frames are valid after damage. Include the wal-index hash and header layouts as pure functions. Compare with WAL files SQLite leaves behind, every truncation length of one, and 500 single-byte changes: the last valid commit must match what SQLite recovers.

## fault-model

A deterministic model of a file system for storage tests: volatile and durable images, write, short write, sync, truncate, rename, unlink and directory sync, with EIO, ENOSPC and a crash possible at every step, reordered and lost unsynced writes, and torn sectors. State the exact durability assumptions in the module header. Same seed, same trace. It must be able to stand in for the real file operations of the vfs unit, so define that operation interface here as a record of procedures.

## vfs

The real implementation of the fault-model operation interface on XSH's open-file handle. Every read, write, sync, truncate and lock uses the descriptor that was opened; nothing reopens by path. Update src/contracts/session.xsh to hold the handle. Prove that renaming or replacing the path does not redirect I/O, and that errors keep their operating-system code. The coordinator must approve the contract change.

## locks

SQLite's rollback-journal lock protocol: SHARED, RESERVED, PENDING and EXCLUSIVE on their byte ranges, upgrades, downgrades, busy handling and hot-journal checks. Test against real SQLite processes in both directions, two connections in one process, and an unrelated descriptor of the same file being closed. macOS and Linux count separately.

## pager

Commit a snapshot's overlay to an open file. Take authority from the lock handle, then compare the snapshot's base generation with the file and fail with BusySnapshot if it differs. Bound the page cache. A copied or stale snapshot must never commit. Test on the fault model.

## rollback

Atomic commit with a rollback journal in DELETE mode, hot-journal recovery, synchronous levels, and savepoint-safe spilling if dirty pages exceed the limit. On the fault model, crash at every step of commits and of recovery itself: the file afterwards holds the old state or the new one, never a mix, and a commit reported as done survives. Then SQLite recovers journals this engine left, and the reverse.

## file-engine

Open database files read-only, read-write and create, through the engine: locks, journal commits, busy timeout, schema changes made by another process, close. Reference script: SQLite and this engine take turns writing one file, at least 200 rounds, with integrity_check after each; then the same with two processes at once.

## wal-read

Read a WAL database that SQLite is writing: wal-index lookup, read marks, snapshot lifetime, recovery when no other process is there. Access the -shm file through the shared mapping from shared-map, not with positioned reads and writes; dev/shm/README.md says why.

## wal-write

Append commits, checkpoint in PASSIVE, FULL, RESTART and TRUNCATE modes, autocheckpoint, and switching to and from WAL. Never pass a reader's mark, whether the reader is SQLite or this engine. Prove with crash runs on the fault model and with real SQLite readers and checkpointers.

## crash

A seeded campaign over the engine on the fault model: random transactions, a crash at a random step, recovery, then compare with the last acknowledged commit. Also kill real processes with SIGKILL. Print the seed and the smallest failing trace. Killing a process does not prove power-loss safety, so do not claim it.

## backup

Online backup while a writer is active, and VACUUM INTO. The copy opens in SQLite with integrity_check ok and holds one committed state. An interrupted backup never leaves a file that looks complete.

## replay

Run every public script in dev/inventory/replay and every traced workload through the engine and SQLite, and compare all results and final tables. Private workloads run from the private repository with the same script.

## wal-engine

Integrate WAL into the SQL engine's file layer: file databases opened through src/api/file.xsh use WAL when the database header says WAL or when PRAGMA journal_mode = WAL switches them (src/io/wal_write.xsh enter_wal/leave_wal), commits append frames and update the wal-index through the mapped -shm, reads take snapshots through src/io/wal_read.xsh (read marks, snapshot lifetime, recovery when no other process holds the locks), checkpoints run on demand and by autocheckpoint. SQLite readers, writers and checkpointers must interoperate with the engine on the same file in both directions, WAL-mode opens stop being refused, and engine WAL files pass SQLite's PRAGMA integrity_check. PRAGMA journal_mode on a file connection reports wal after switching and delete after switching back; :memory: behavior stays as it is. Also wire the landed backup module into the SQL engine: AST RunVacuum with an INTO target runs backup.vacuum_into through backup.target_path for file and :memory: connections without requiring write access (SQLite allows VACUUM INTO from a read-only source); plain VACUUM without INTO runs backup.compact_snapshot on file connections and fails closed elsewhere if not supported. Unsupported WAL or VACUUM forms fail closed by name. Check: xsh tests/api/wal_file_reference.xsh.

## wal-crash

End-to-end WAL crash recovery through the engine's file connections: seeded crash campaigns where an engine connection using WAL is interrupted at random steps of commit, checkpoint (all four modes) and WAL recovery, then reopened and compared with the last acknowledged commit and with SQLite's recovery of the same WAL; real SIGKILL of the driver during WAL writes, recovered by the engine and by SQLite with equal rows. Each campaign prints its seed and a minimized failing trace and carries a negative control; the output states process kills exercise kernel process death, not power-loss safety. Check: xsh tests/fault/wal_campaign.xsh.

## replay-full

Complete native consumer replays: all four public scripts in dev/inventory/replay run to completion through the native engine and compare equal with SQLite (columns, typed rows, changes, last_rowid, errors and final table dumps), closing every unsupported class they hit today: journal mode (through wal-engine), partial indexes, expression indexes, CHECK expressions in the DML paths, the JSON functions the scripts use, PRAGMA database_list, ATTACH, trigger-body SELECT with FROM and NEW/OLD, DML WITH, and remaining subquery forms. The check passes only when xsh dev/replay/run.xsh reports pass=4 with zero unsupported classes and xsh dev/replay/run.xsh --strict passes. The runner keeps a permissive diagnostic mode (the default) separate from the strict qualification gate (--strict): strict fails on any unsupported, missing, partially executed, divergent or crashed replay, and its negative controls prove each of those failure classes fails the gate while permissive mode still reports the same diagnostics without gating; private replay directories run with the same script. The unit may change the shared contracts and parser this needs (AST ATTACH and DETACH statements; attached-database state on Connection and SavepointFrame so transactions and savepoints restore it) and update tests outside the engine paths whose expectations go stale as the classes become supported (sql parser and differential, CLI protocol, and the refusal lists in tests/rel, tests/api, tests/catalog, tests/storage, tests/fts and tests/io), recording each contract change and its invariant in the commit message.

## engine-review-fixes

Close the remaining findings of the read-only engine review. PRAGMA integrity_check(table) and quick_check(table) honor their argument like SQLite: a table or view name checks only that table's trees (ok when it is intact, no page-level lines for other objects, no such table error for unknown names), and a positive integer N limits the reported error rows to N. PRAGMA foreign_key_check fails closed on an unparsable integrity line instead of skipping it. Delete the dead DML paths: src/rel/dml/insert.xsh run_insert and src/rel/dml/update_delete.xsh run_update are called only from tests; point tests/rel/dml/insert_reference.xsh, tests/rel/dml/update_delete_reference.xsh and tests/api/pragma_reference.xsh at the production conflict.xsh/engine paths while keeping their oracle comparisons, and remove helpers left unused by the live code. Add oracle regression tests through engine.step for the review's already-landed fixes: query_only DML and DDL refusal with changes() zero, deferred FK check on RELEASE, case-insensitive savepoints and a real empty-name savepoint distinct from BEGIN, changes() after failed DELETE (preserved on validation errors, reset on constraint failure), last_insert_rowid after an FK-rejected multi-row INSERT, and PRAGMA integrity_check/quick_check table and numeric arguments. Where tests expose a divergence whose fix lies in src/rel/dml/conflict.xsh (for example INSERT source row arity and RETURNING resolution order: SQLite reports the column-count error before resolving RETURNING columns), fix it there against the SQLite oracle. Check: xsh tests/api/engine_correctness_reference.xsh && xsh tests/api/pragma_reference.xsh && xsh tests/rel/dml/insert_reference.xsh.

## unsafe-modes

Durable defaults stay intact. Add an explicit unsafe, non-durable operating contract for the two journal_mode/synchronous modes real consumers use on transient or auxiliary databases: journal_mode=OFF and synchronous=OFF. A file connection accepts either setting only when opened with an explicit named opt-in profile (for example OpenOptions.durability = .UnsafeNonDurable, carried on the connection state and shown in receipts and CLI output); without the opt-in both PRAGMA journal_mode = OFF and PRAGMA synchronous = OFF fail closed by name with an explanatory message, and every default connection remains durable (DELETE/WAL journal, synchronous FULL/NORMAL). Under the opt-in profile the engine matches SQLite semantics: journal_mode=OFF returns off and commits write pages with no rollback journal and no rollback atomicity, synchronous=OFF skips syncs; the unsafe profile is excluded from crash-consistency qualification (rollback, WAL, crash and wal-crash campaigns keep running only durable profiles, and the qualification receipt records which profile ran). Write tests/api/unsafe_mode_reference.xsh comparing against SQLite 3.54.1: default refusal of both settings, the opt-in returning off and creating no -journal, rollback not restoring after a write in OFF mode, synchronous=OFF accepted only under opt-in, and a negative control; document the contract, the opt-in API, exactly what is guaranteed and not guaranteed, and why acceptance is separate from crash-consistency qualification in docs/unsafe-modes.md. Update conformance/scope.tsv so journal-mode-off and pragma-journal-mode-off are covered by tests/api/unsafe_mode_reference.xsh and leave the BLOCKER list (no silent reclassification to conditional). Check: xsh tests/api/unsafe_mode_reference.xsh.

## scope-blockers

Resolve the remaining scope-freeze blockers with actual implementation or oracle-backed contract tests, never by reclassifying features: allow-extension-false and api-extension-load-refused (engine fails closed by name for loadable-extension surfaces, SQL load_extension() and the open option, matching SQLite's default not authorized refusal, with an oracle-backed contract test); analyze (parser accepts ANALYZE and ANALYZE table, the engine computes SQLite's sqlite_stat1 rows for tables and indexes and writes/updates sqlite_stat1, compared against SQLite 3.54.1 in a reference test, no longer refused by name); api-prepare-cached (a real prepared-statement cache keyed by SQL text on the engine/driver, invalidated when the schema cookie changes, oracle-backed test comparing cached and uncached results and recompilation after schema change); disable-wal-option (oracle-backed contract test proving opening a file database never initializes or changes journal mode: a DELETE database stays DELETE with no -wal file and a WAL database stays WAL). Update conformance/scope.tsv with the new tests and move each resolved feature from blocker to covered (never to conditional); adjust the frozen coverage assertions in conformance/freeze.xsh to the new covered and blocker counts (no blocker may be removed without a named test in scope.tsv), and run xsh conformance/freeze.xsh and make conformance. Check: xsh tests/api/scope_blockers_reference.xsh.

## qualification

Implement `make qualify` and the C6 correctness-admission gate over the exact integrated revision, fresh on each host. It measures the current commit (recorded in every receipt) on macOS arm64 (the host), Linux amd64 musl and Linux arm64 musl (containers from the pinned Alpine image digest of dev/linux/run.sh, extending dev/linux/ or dev/qualify/ as needed), writing one receipt per host into conformance/receipts/ plus a summary conformance/qualification.tsv. Per host, fresh: make check (type check, unit tests, ledger), pure, conformance controls, steal checks (AT LEAST: make controls, interop, differential), the full 622-file corpus natively (not only the smoke subset), all 22 packs each classified whole/partial/divergent/unsupported/limited/timeout/crashed with fixed denominators (dev/conformance/account.awk rules; missing or partial rows never pass), the rollback and WAL crash campaigns (tests/fault/campaign.xsh and wal_campaign.xsh, durable profiles only; the unsafe profile is excluded and recorded as such), strict consumer replays (xsh dev/replay/run.xsh --strict), and conformance/freeze.xsh (scope denominator and required-feature-to-test mapping). Receipts record commit, host/arch/libc/kernel, tool digests, per-check status and exact counts (files pass/partial/divergent/unsupported/limited/timeout/crashed, records passed/total, pack totals, campaign counts), and the durability profile used. Historical ratchet scores in conformance/native.tsv are never used as the exact-head measurement: the receipts carry their own fresh numbers. `make qualify` exits 0 only when every host passed and every required case passes (C6 open); otherwise it exits nonzero, records which required debt remains, and C6 stays closed. Add a negative-control check (`xsh dev/qualify/check.xsh`, the unit check) proving the gate rejects incomplete receipts (a host marked pass with a missing required case fails; missing host fails; partial/unsupported/timeout/limited/divergent/crashed record fails; stale commit receipt fails; durable-only profile requirement), and that a complete synthetic receipt set passes. Record the exact-head measurement and remaining required debt in docs/roadmap.md Status, separate from the historical ratchet numbers. Update docs/qualification.md with how to run make qualify and what each receipt holds.


## qualify-full

Run the full-corpus exact-head qualification measurement and record it. Claim conformance/receipts/, conformance/qualification.tsv, dev/qualify/, docs/roadmap.md and docs/qualification.md. Run `make qualify` (sh dev/qualify/run.sh) at the exact current HEAD with the full 622-file corpus manifest (QUALIFY_CORPUS_LIMIT unset), on macOS arm64, Linux amd64 musl and Linux arm64 musl (pinned Alpine containers), using a detached background run with progress logs since the full run is long. The receipts must record corpus_scope=full, the exact commit, cap, durability profile durable with unsafe excluded, every check, and exact counts per class (pass/partial/divergent/unsupported/limited/timeout/crashed/missing files and records passed/total) plus pack totals, campaigns, strict replays and freeze. Run dev/qualify/gate.xsh and record the honest outcome (expected: C6 closed with the exact remaining required debt list: corpus files nonpassing and packs divergent). Commit the receipts, summary and roadmap Status update (separate from the historical ratchet score in conformance/native.tsv). Check: xsh dev/qualify/check.xsh.

## dml-debt

Fix the remaining divergent records in the write packs against the SQLite 3.54.1 oracle: write_conflict 211/214 (3 records), write_foreign_key 225/239 (14), write_trigger 161/167 (6), write_update_delete 150/165 (15). Work in src/rel/dml/ (conflict.xsh, foreign_key.xsh, trigger.xsh, update_delete.xsh) and tests/rel/dml/; the owns also hold src/api/pragma.xsh for the PRAGMA defer_foreign_keys and PRAGMA recursive_triggers settings (values, execute branches, reset at transaction end), and src/api/engine.xsh joins the owns once corpus-debt lands so the DML and commit paths can read the connection flags (engine.xsh is held by corpus-debt now; prepare those hooks and apply them when told). Never edit the packs tests/packs/*.test (they are written from the SQLite documentation and are the spec). For each divergent pack record, find the SQL, compare engine vs SQLite semantics and error codes/messages, fix the engine generally, and add oracle-backed reference cases under tests/rel/dml/ covering the class. Also run the related reference suites (tests/rel/dml/conflict_reference.xsh, foreign_key_reference.xsh, trigger_reference.xsh, update_delete_reference.xsh, insert_reference.xsh) and `sh dev/conformance/pack.sh both write_conflict write_foreign_key write_trigger write_update_delete`. Check: sh dev/conformance/pack.sh both write_conflict write_foreign_key write_trigger write_update_delete exits 0 with all four packs whole (pass) on both the oracle and the native driver; any remaining record that cannot be fixed must be reported with evidence rather than by editing packs.

## schema-fn-debt

Fix the remaining divergent records in function_date 54/63, function_scalar 221/225, schema_alter_drop 209/211 and schema_create 203/220 against the SQLite 3.54.1 oracle. The owns hold src/rel/functions/, tests/rel/functions/ and tests/catalog/ while corpus-debt works on temporary views and REINDEX in src/catalog/; src/catalog/, src/rel/query/functions.xsh, src/rel/query/core.xsh, src/rel/row_expr.xsh and src/api/engine.xsh join the owns when corpus-debt lands. Work in src/rel/functions/ and tests/rel/functions/ and tests/catalog/ for now; never edit the packs tests/packs/*.test (they are the spec). Fix each divergent record's SQLite semantics generally (function edge cases: NULL/type coercion/format; schema create/alter/drop edge cases incl. dependencies and sqlite_schema text) and add oracle-backed reference cases under tests/rel/functions/ and tests/catalog/. Run the related reference suites (tests/rel/functions/date_reference.xsh, scalar_reference.xsh, aggregate_reference.xsh, json_reference.xsh, tests/catalog/*_reference.xsh) and `sh dev/conformance/pack.sh both function_date function_scalar schema_alter_drop schema_create`. Check: sh dev/conformance/pack.sh both function_date function_scalar schema_alter_drop schema_create exits 0 with all four packs whole on both drivers; report any unfixable record with evidence instead of editing packs.

## corpus-debt

Close the nonpassing sqllogictest corpus files surfaced by the exact-head measurement: slt:evidence/slt_lang_reindex is unsupported because REINDEX is refused by name (implement REINDEX: parser accepts REINDEX [schema.]name? and REINDEX with no argument, engine rebuilds the named index or all indexes of a table from the table contents and updates sqlite_schema, oracle-backed reference test against SQLite 3.54.1), and slt:evidence/slt_lang_createview is divergent 19/23 (find and fix the engine's semantic divergence against SQLite for the CREATE VIEW statements in that file; add oracle cases). Work in src/contracts/ast.xsh, src/sql/parser.xsh, src/api/engine.xsh, src/api/file.xsh, src/catalog/create.xsh, src/catalog/change.xsh, src/rel/query/, tests/sql/, tests/rel/query/, tests/api/engine_reference.xsh, tests/cli/protocol.xsh (temporary views for slt_lang_createview, REINDEX for slt_lang_reindex; REINDEX matches SQLite: indexes are rebuilt in place, sqlite_schema rows and schema_version unchanged, no matching name fails with unable to identify the object to be reindexed, unknown database names fail, read-only and query_only refuse only when an index is rebuilt). Never edit conformance/cases.tsv or the pinned corpus; the empty file slt:index/view/10/slt_good_0 has no records in the pinned corpus and is a recorded disposition question for the coordinator, not for you to reclassify. Run the two files natively with `xsh dev/conformance/run.xsh --driver native --memory --select slt:evidence/slt_lang_reindex --select slt:evidence/slt_lang_createview --out .work/tmp/corpus-debt.tsv` (or through `sh dev/conformance/pack.sh`), the full sqllogictest smoke files sql_language_* and evidence files, tests/sql/parser.xsh, tests/sql/differential.xsh, tests/api/engine_reference.xsh, purity and xsht check. Check: xsh dev/conformance/run.xsh --driver native --memory --select slt:evidence/slt_lang_reindex --select slt:evidence/slt_lang_createview shows both files pass whole.

## tractability

Profile-backed algorithmic fixes that make the full 622-file correctness corpus and the 22 packs executable within practical resource limits, without weakening correctness and without starting the performance campaign. The principal permits narrowly scoped algorithmic improvements necessary to complete qualification — pathological query complexity, not competitive benchmarking or micro-optimization — and requires every change to preserve differential correctness. Build a profiling harness under dev/tractability/ (for example a profile script that measures per-query elapsed time or work on synthetic tables matching the pathological corpus shapes: large sqllogictest tables with indexes, joins, subqueries, aggregates, ORDER BY) and record where time goes on the large corpus files (slt:select1-5, slt:index/random/1000/*, slt:index/orderby*/*, slt:index/orderby_nosort/*/*, slt:random/*). Fix the dominant pathological patterns in src/rel/query/, src/rel/operators/ and src/storage/tree/ — for example index seeks for equality/range and rowid lookups instead of full table scans or nested loops where the WHERE clause admits them, avoiding repeated re-evaluation of uncorrelated subqueries and per-row rescans in correlated forms, single-pass grouping instead of repeated scans, streaming rather than unbounded materialization, avoiding quadratic row copying — keeping observable results byte-for-byte equal to SQLite 3.54.1 (the query reference suites, packs, differential and strict replays must stay at zero mismatches/differences). Record before/after evidence per fixed pattern (timing or operation counts on a named corpus file with a stated cap) in the commit messages and docs/roadmap.md Status. Check: sh dev/tractability/check.sh runs the profile scenarios and the affected correctness suites and passes when the pathological scenarios complete within the recorded budget with all comparisons clean. Do not start competitive benchmarking, tuning loops, or changes aimed at the locked performance campaign; this unit is only the algorithmic tractability needed for qualification.

## tractability-2

Second round of profile-backed algorithmic fixes for qualification (the principal permits narrowly scoped tractability work needed to execute the full correctness corpus; the performance campaign stays locked). The first exact-head full-corpus run at eeb4c4b with the first tractability round still times out on most slt:index/* random files under the 900 s per-file cap: the macOS shard logs show slt:index/between/100/slt_good_2 timeout at 131 executed, slt:index/commute/10/slt_good_0 timeout at 155, slt:index/orderby/10/slt_good_16 timeout at 671, slt:index/delete/1000/slt_good_0 timeout at 1007, slt:index/in/10/slt_good_1 timeout at 520, slt:index/in/1000/slt_good_0 timeout at 1007 (i.e. a few hundred to a thousand records of ~1000-3000 in 900 s, roughly 1-7 s per query on the loaded host). Profile these corpus shapes (run the actual corpus files from .work/src/sqllogictest with `.work/tools/xsh dev/conformance/run.xsh --driver native --memory --file-timeout-ms 60000 --select <id>` and read their statement/query shapes; also dev/tractability/profile.xsh) and fix the dominant remaining cost: likely per-query table re-materialization or full scans where index seeks apply, repeated index scans per query, ORDER BY/GROUP BY/DISTINCT without index order, rowid math, correlated subquery re-evaluation, join orders, or expression evaluation overhead. Every change must preserve differential correctness (all reference suites, packs, differential and strict replays at zero differences; extend dev/tractability/check.sh with profile scenarios matching the pathological files and a recorded budget/operation count, and add oracle cases in tests/rel/query/). Record before/after numbers (elapsed_ms and executed records on named corpus files with a stated cap) in commit messages. Check: sh dev/tractability/check.sh passes with the new scenarios within budget and the correctness suites clean. Do not start competitive benchmarking or tuning aimed at the locked performance campaign.

## tractability-3

Third round of profile-backed algorithmic fixes for qualification (the principal permits narrowly scoped tractability work needed to execute the full correctness corpus; the competitive performance campaign stays locked). The exact-head run at 61ba039 timed out on slt:index/between/100/slt_good_0, slt_good_1 and slt_good_3 on the Linux amd64 box (2737-4177 of 10123 records at the 900 s cap) and the whole corpus is far too slow for a practical qualification (box: 25 files in 45 min). Profile (`xsht profile dev/tractability/corpus_profile.xsh -- <file> --start 160 --end 166`, saved JSON .work/tmp/b100-prof.json) shows three costs:

1. Interpreted filter per row. The WHERE clauses contain `IN (SELECT ...)` subquery markers (ast.Function with the subquery marker name from subquery.make_in_marker), so `fast_expr.compile` returns null in `fast_filter_expr` and `project_row` evaluates the filter through `evaluate_expr_scalar` -> `eval_query_expr` -> `evaluate_logical_expr`. `evaluate_logical_expr` calls `subquery.syntactic_collation(original)` and `logical_simplify(original)` (a full subtree rebuild) and `contains_marker` on each side at EVERY AND/OR node on EVERY row: for 200 row evaluations of two queries: 13,996 logical_simplify calls and 77,600,000 allocations, 44,364 syntactic_collation calls, 22,336 contains_marker calls, 60,760,097 allocations under eval_query_expr; the bracket is 2,451 ms of the 2,807 ms total and the worst single query took 1.5 s for 100 rows (about 0.9-14 ms per row). Fix the architecture of that hot path: either teach fast_expr the IN/EXISTS/scalar markers so the whole filter compiles (an IN marker can test the compile-time precomputed membership set in `runtime.subqueries[index].membership` via `membership_applies` and the key set, exactly as `evaluate_marker_in` does; a marker whose entry has no membership can make compile return null) or, if any marker stays interpreted, compile the predicate into a prepared per-query structure that carries the simplified shape, the syntactic collation and the contains-marker bits per node so no per-row subtree walk remains. Truth values (three-valued logic, short-circuit order, NULL semantics), collation metadata (`collation`/`explicit` on the produced QField), affinity handling and error behaviour must stay identical to SQLite.
2. real_is_nan allocates. `src/rel/value/number.xsh` `real_is_nan` calls `bits_from_float` (bytes.pack_float plus a byte loop) on every real comparison: 74,606 calls and 505 ms exclusive (1.49 million allocations) in the same profile; make it allocation-free (a float self-comparison or an equivalent builtin) and keep NaN, +-infinity, -0.0 and integer-vs-real comparison tests exact.
3. Index leaf inserts decode and validate the whole page per row. `src/storage/tree/index_write.xsh` insert_leaf/leaf_records/decode_cell/validate_records: for 400 index row inserts there were 69,300 record decodes, 67,914 compare_records (validate_records walks and compares every cell of the leaf on every insert), 120,800 parse_index_leaf calls and page decode/encode of the whole leaf; `INSERT INTO tab3 SELECT * FROM tab0` (100 rows, 4 indexes) took 2.5 s and the four setup inserts 8.4 s. Place the new cell by binary search over decoded key offsets (decode cells lazily as the search narrows) and stop re-validating the whole leaf on every insert on the normal path (keep validation in tests or behind an explicit check hook), keeping page images, cell ordering, unique/partial index checks and index scans byte-identical to SQLite.

Targets, measured with a fixed scenario recorded in dev/tractability (profile.xsh scenarios plus a `between_100` corpus-mirror with an IN (SELECT ...) subquery term, and bounded slices of the real corpus files via `dev/tractability/corpus_profile.xsh` / `dev/conformance/run.xsh --select <id> --file-timeout-ms N`): slt:index/between/100/slt_good_0 (10123 records, 100 rows per query) should reach at least 5x fewer milliseconds per record than 61ba039 (61ba039 measured about 0.16 s per query on this host, 0.26 s per query on the x86_64 box), and the 10-row shapes (slt:index/between/10, commute/10, orderby/10, delete/10, in/10) likewise; the setup INSERT..SELECT statements should drop by an order of magnitude. Every change preserves differential correctness: all reference suites (tests/rel/query/*, tests/rel/value*/, tests/rel/dml/*), conformance packs on both drivers, differential, strict replays at zero differences. Extend dev/tractability/check.sh with the new scenario(s) and cases. Check: sh dev/tractability/check.sh passes with the new scenarios within budget and the correctness suites clean. Record before/after numbers in commit messages. Do not start competitive benchmarking or tuning aimed at the locked performance campaign.

## tractability-4

Fourth round of profile-backed algorithmic fixes for qualification (narrowly scoped tractability work permitted to execute the full correctness corpus; the competitive performance campaign stays locked). The exact-head 8283154 runs show the remaining timeouts are all slt:index 1000-row-table shapes at the 900 s per-file cap: between/10 (~10030 records: box 8598, 8534, 9036 of ~10030 at 900 s), between/100 (~10121 records: box 4304-7853; mac passes slt_good_1/3, others), between/1000 (3792 records: box 1742, mac 3419 — needs ~11%), commute/1000 (10034 records: arm64 7218-7303 at load ~20). Those shapes are the bulk of the heavy corpus (574 of 622 files have >=9000 records, including orderby/10, orderby_nosort/10, commute/10, in/10, delete/10, random/10, 100 and 1000 variants) and stay borderline on slower/loaded hosts, so the full-corpus qualification needs roughly 2-3x more throughput on them (1.1-1.4x on the fastest hosts).

Profile them at current main (`xsht profile dev/tractability/corpus_profile.xsh -- <file> --start N --end M`; `.work/tools/xsh dev/conformance/run.xsh --driver native --memory --file-timeout-ms N --select slt:index/between/100/slt_good_1`, slt:index/between/10/slt_good_2, slt:index/between/1000/slt_good_0, slt:index/commute/1000/slt_good_1) and fix the dominant costs in the filter/seek path for 1000-row tables: likely the per-row cost of evaluating the long OR/AND IN-subquery predicates (fast_expr recursion, repeated sub-comparisons, collation/affinity conversion and value copying per comparison), building result rows and sorting (`rowsort` produces many rows: select pk from 1000-row tables, up to 1000 rows per query), per-query setup re-derivation (predicate compile per query is fine, but ensure no per-row restructure), index scan vs full scan choice, and page decode for large tables. Keep differential correctness: three-valued logic, collation, affinity, IN-subquery membership semantics, row order (rowsort compares sorted values), all references/packs/differential/strict replays at zero differences. Extend dev/tractability/check.sh with a 1000-row-table scenario mirroring these shapes and bounded corpus slices with calibrated budgets. Record before/after per-record and per-query numbers on named corpus slices in commit messages. Do not start competitive benchmarking or tuning aimed at the locked performance campaign.
Also includes the 10000-row-table delete shape: slt:index/delete/10000/slt_good_0 (20347 records: 20000 single-row INSERTs into tab0 in two passes, tab1..tab4 built by INSERT..SELECT with ~25 indexes, 100 DELETE ... WHERE statements and their NOT-inverse queries; the 8283154 arm64 run executed 18719 records in 900 s before the cap, the threadripper probe 10099). After delete-tree-fix lands (statement atomicity + driver limits), measure it at the 900 s cap and bring it within the cap: profile the 10000-row setup inserts (tab1..tab4 with 4-5 indexes each), the DELETE ... WHERE scans/rowid deletes over 10000-row tables and their indexes, and the NOT-inverse queries (full scans returning ~2000-8000 rows), then fix the dominant costs. Add a bounded scenario mirroring this shape to dev/tractability/check.sh.

## delete-tree-fix

Correctness bug found in the exact-head 8283154 qualification run (linux-arm64): slt:index/delete/10000/slt_good_0 records divergences in the first DELETE section (the arm64 run: executed 18719, passed 18678, divergent 36 before the 900 s cap; reproduced on threadripper: 10 divergent by record 10099; local slice probe records 10019-10045). The first divergences are exact:

- line 30101 `DELETE FROM tab3 WHERE col3 <= 78747`, then line 30107 `query I rowsort label-0` / line 30108 `SELECT pk FROM tab3 WHERE NOT (col3 <= 78747)` expects `2105 values hashing to 4ee88589fde17b5ec86f83c1046f468f` (what SQLite 3.x gives, and what the native engine gives for tab0, tab1 and tab2 just before) but the engine returns 0 values (hash d41d8cd9...).
- line 30113 `DELETE FROM tab4 WHERE col3 <= 78747`, line 30119 same NOT query on tab4: 0 values instead of 2105.
- tab0 (no index), tab1 (indexes col0, col1, col3, col4), tab2 (col1+col4 DESC, unique col4) all pass the same DELETE + NOT query. tab3 (indexes col3 DESC, col1 DESC) and tab4 (unique col4 DESC, col0) fail.
- delete/10, delete/100 and delete/1000 of the same generated family pass (1000-row tables), between/10..1000 and others pass; this is the first 10000-row table delete shape in the corpus.

Reproduce quickly: the slt file is `.work/src/sqllogictest/test/index/delete/10000/slt_good_0.test` (records: 0 CREATE tab0, 1..10000 INSERT INTO tab0 VALUES, 10001..10018 CREATE tab1..tab4 with indexes and INSERT INTO tabN SELECT * FROM tab0, 10019 SELECT pk FROM tab0 WHERE pk IS NULL, 10020 DELETE FROM tab0 WHERE col3 <= 78747, 10021/10022 the two queries, 10023 tab1, 10026 tab2, 10029 tab3, 10032 tab4, ...). The quickest reproduction is a reduced in-process script (create tab0 with the file's 10000 rows, create tab3/tab4 with their indexes, INSERT INTO tabN SELECT * FROM tab0, `SELECT count(*) FROM tabN`, then the DELETE and the two queries; compare with sqlite3). A `dev/tractability/corpus_profile.xsh file --start 0 --end 10045 --slow 5` also works at ~10 min; or run `.work/tools/xsh dev/conformance/run.xsh --driver native --memory --file-timeout-ms 900000 --select slt:index/delete/10000/slt_good_0 --records 10019:10045 --prefix-statements --out /tmp/x.tsv` (the runner now keeps divergence details on timeout; ~11 min, mostly the 10000-row setup).

Decide which stage is wrong: (a) did `INSERT INTO tab3/tab4 SELECT * FROM tab0` actually insert 10000 rows (check count right after; maybe the bulk insert with DESC indexes / unique checks inserted fewer or zero, silently reported ok), (b) did `DELETE FROM tab3 WHERE col3 <= 78747` delete more rows than matching (e.g. an index probe over a DESC index like idx_tab3_0 used with reversed bounds deleting everything, or the delete loop re-reading a lazy page), or (c) did the `NOT (col3 <= 78747)` query itself return nothing while the rows exist (fast_expr NOT folding from tractability-3 091666e? But then tab0-2 would fail too). Note tab4 has no index on col3 at all, so a col3-index-probe bug alone does not explain tab4 unless the table scan/delete is affected.

Scope: fix the root cause in src/storage/tree/ (fast_page, index_write, table_write, index, table — the tractability-3 lazy leaf splices, delete_interior, insert_leaf/interior, unique checks, search scans), src/rel/dml/ (delete path, conflict insertion of SELECT results), src/rel/query/ or src/rel/value/ (expression evaluation/folding) as the evidence points. Audit whether the same lazy insert/delete splice paths misbehave for other 10000-row table shapes (INSERT INTO ... SELECT with indexes incl. DESC and UNIQUE, DELETE by rowid scan, UPDATE), i.e. the family of queries in delete/10000 and index/write families. Add a fast regression test (tests/rel/dml/ or tests/storage/tree/ plus a tractability scenario) comparing against SQLite with 10000-row tables for the insert-select+index+delete+NOT-query sequence, and make sure it runs in reasonable time (use the engine API directly; per-file budget). Every fix keeps differential correctness: all references, packs on both drivers, differential, strict replays at zero differences; the slt:index/delete/10000/slt_good_0 probe (at least records 0..10120) must show divergent=0 and the expected 2105-row hashes. Check: sh dev/tractability/check.sh + the new regression test. Report the root cause, the fix, before/after (the probe row and time), and any remaining concerns.

ROOT CAUSE EVIDENCE (coordinator, full probe with the patched runner, detail text from the CLI driver):
- "line 30045: statement ok failed: dirtying 1 more pages would exceed the limit of 1000 with 1000 already dirty | line 30051 | line 30054 | line 30057 | label label-0 hash d41d8cd9... differs from earlier 4ee88589...; line 30107: expected a hash but result has 0 values below threshold 8; | line 30119 | ... label-15/30/45/... the same" (executed 13529 passed 13488 divergent 36).
- `src/cli/main.xsh` `driver_limits()` opens every driver connection with `dirty_pages: 1000, sort_rows: 1000` (in-memory snapshots keep every touched page in the session overlay, so the limit is cumulative over the file). The 10000-row setup (tab0 10000 rows + tab1..tab4 with ~25 indexes, each an INSERT..SELECT) crosses 1000 dirty pages during/after tab3's indexes: the INSERT INTO tab3 SELECT (line 30045) fails with ResourceLimit -> divergent; the table stays empty -> the NOT queries return 0 rows -> 32 more divergences. Then CREATE UNIQUE INDEX (30051), CREATE INDEX (30054), INSERT INTO tab4 SELECT (30057) also fail with the same "1000 already dirty" because the failed statement left its partial pages in the connection overlay.
- So two defects: (1) the corpus driver's resource limits (dirty_pages 1000, sort_rows 1000) are far below what 10000-row corpus statements need (compare in-process tooling: corpus_profile uses dirty_pages 100000, sort_rows 1000000); (2) a failed statement is not atomic: the engine returns the partially-written connection (merged_write / DmlFailure.Failed connection), so partial pages and rows survive a failure. SQLite rolls the failed statement back (statement journal); only ON CONFLICT FAIL keeps rows before the violation and ROLLBACK/ABORT follow their own rules (already implemented in src/rel/dml/conflict.xsh). Fix both: raise the driver limits (sane values, documented; keep ResourceLimit an honest class), and make a failed statement roll back its own changes (autocommit: whole transaction snapshot; inside an explicit transaction: to the pre-statement state, preserving earlier statements, and keep the ON CONFLICT/ROLLBACK semantics). Check whether other failure classes (constraint ABORT, trigger RAISE(ABORT), ResourceLimit) already roll back or leak partial state, with oracle-backed tests for each against sqlite3.
- Also note delete/10000 is the largest corpus file (20347 records; the arm64 run reached 18719 executed in 900 s) so it will likely remain a timeout after the fix: measure the post-fix time; speed for the 10000-row shapes belongs to tractability-4 (its brief is being extended), not this unit, unless a small obvious win falls out of the fix.
## qualify-resume

Make full-corpus qualification resumable at individual corpus-file granularity (principal steering, 710fd068): expensive qualification runs have been interrupted repeatedly (host restarts, quiet windows, 900 s caps) without producing complete receipts; the remaining problem is making comprehensive qualification economically executable. No architectural expansion: this lives inside dev/qualify/ and the receipt format.

Requirements:
1. Atomic per-file receipts written as each corpus file finishes: one row per corpus file (the run.xsh/account.awk fields: id, outcome pass/timeout/divergent/unsupported/limited/crashed/missing, executed, passed, divergent, unsupported, limited, detail clipped) keyed by the exact execution identity. Write each file's row atomically (tmp file + rename, fsync where available) so an interruption never leaves a partial row; a run interrupted mid-file must leave the previous complete files intact and the in-flight file absent (it will re-run). Similarly keep the other per-host pieces (pre-corpus checks, packs, crash/WAL campaigns) resumable or simply re-run cheaply.
2. Key by the 5-tuple: engine revision (exact commit SHA), toolchain digest (tools.toml pinned xsh/xsht sha256 for the host + oracle adapter stamp + container image digest where used), corpus revision (c93ac416... plus each file's own sha256), host identity (host name, arch, libc/distribution, kernel, emulated flag), execution configuration (cap_ms, shards/JOBS, file-timeout semantics, driver flags as canonical text). Store the key in a small header/index per host receipt dir and repeat the key fields in each per-file receipt row (or a companion key column). A stored per-file receipt may be reused only when all five match exactly.
3. Resume in measure.sh/run.sh (e.g. QUALIFY_RESUME=1 or automatic when a matching receipts dir is passed via QUALIFY_RECEIPTS_DIR or the default scratch dir): shard workers skip any corpus file that already has a matching valid receipt and copy it into the new run's reports/score (counted executed and pass/fail exactly as recorded); every other file runs normally. A key mismatch re-runs the file; stale/partial/corrupt receipts are ignored and re-run, never merged. Resume must never change the result of an uninterrupted run (prove it: same score/reports/receipt as a fresh run on a small synthetic or bounded corpus).
4. Never combine results across engine revisions for C6 acceptance: gate.xsh must require every per-host receipt's per-file rows to carry the same engine revision equal to the receipt commit and the key fields to match the receipt; reject any receipt set mixing engine revisions, toolchains, corpus revision, host arch or execution config. Add negative controls to dev/qualify/check.xsh (mixed-revision resume file rejected; key mismatch forces re-run rather than merge; stale toolchain digest rejected; partial denominator rejected; resumed complete synthetic set accepted; a resumed receipt equal to the fresh control accepted).
5. Document in docs/qualification.md: receipt layout, the 5-tuple, resume rules, why cross-revision aggregation is refused, how to resume (make qualify QUALIFY_RESUME=1), and the interruption story it solves. Keep the fixed 622-file denominator (621 pass + the verified zero-record slt:index/view/10/slt_good_0), strict classifications and the gate's strictness unchanged.

Check: sh dev/qualify/check.xsh passes with the new controls (the existing 38 controls keep passing); run.sh/summarize.sh/linux.sh/container.sh stay POSIX sh; no changes outside dev/qualify/, conformance/receipts/, docs/qualification.md (docs/roadmap.md is the coordinator's). Report: design (file layout + key fields), commits, controls added, demonstration of an interrupted-then-resumed run, limitations.

## tractability-5

Fifth round of profile-backed algorithmic fixes for qualification (narrow; the competitive performance campaign stays locked). The exact-head 18d3a7e runs at quiet load show the remaining gaps are the 1000-row-table slt:index ORDER BY / rowsort / IN / commute / random shapes (and the 10000-row delete tail):

- linux-arm64 musl (sentry container, JOBS=4, 900 s cap): PASS delete/100 x2, delete/1000 x2; TIMEOUT delete/10000/slt_good_0 at 20325/20347 (22 records short, 99.9%), orderby/1000/slt_good_0 9645/11043 (87%), orderby_nosort/1000/slt_good_0 10377/11040 (94%), orderby_nosort/1000/slt_good_1 9838/11043 (89%).
- macos-arm64 (sentry, JOBS=6, cap 900 s; drivers get 30-97% of a core because the ctrs VM takes ~3.7 cores): all heavy files timeout — delete/100 8166-8705/11145 (73-79%), delete/1000 6473-6581/11924 (54-56%), delete/10000 10015/20347 (49%), commute/1000 5725/11025 (52%), in/1000 4582-4648/11028 (42%), orderby/1000 4272/11043 (39%), orderby_nosort/1000 4234-4586/11040 (38-42%), random/1000_7 4301/11022 (39%). Even at a full core mac would still miss the cap on these (delete/100 ~1020 s, delete/1000 ~1090 s, delete/10000 ~1200 s, commute/1000 ~1140 s, in/1000 ~1430 s, orderby/1000 ~1540 s estimated), i.e. ~1.2-1.7x to go at a full core.
- linux-amd64 threadripper (JOBS=8, load 21-30 from non-fleet builds): 45 pass, 15 timeout (commute/1000 x3 6203-6539, delete/10000 10036, delete/1000 x2 8699-8857, delete/100 10376, in/1000 x2 4791-4927, orderby/1000 4751, orderby_nosort/1000 x2 4852-4909, random/1000 x2 4623-4627, view/10000 10152).

Target: ~1.5-2x more throughput on the 1000-row ORDER BY / rowsort / IN / commute / random shapes and the delete/10000 tail, so arm64 clears at 900 s with margin and mac (JOBS=4 in the next run) clears too. Profile first at 18d3a7e (xsht profile on `dev/tractability/corpus_profile.xsh <file> --start N --end M`, bench_slt.xsh, run.xsh --select <id>), then fix the dominant costs:
1. Engine sort path (src/rel/operators/sort.xsh, src/rel/query/core.xsh, group.xsh): compare_key calls value_compare per comparison through several layers; make_entry builds Entry rows; merge_sort compares List[SortKey] per comparison; ORDER BY on rowid/pk output columns, rowsort of 1000-row results (up to ~1000-8000 values per query), DISTINCT/GROUP BY hashing (sort.row_key builds Str keys per row). Precompute sort keys per row once, hoist collation/direction/nulls handling out of the comparator, specialize the common cases (single integer/text key BINARY ascending, rowid/pk order), avoid per-comparison List[SortKey] indirection and per-comparison value conversion.
2. The rowsort cost in the corpus runner (dev/conformance/run.xsh render_values: renders every cell to Str, joins keys, sorts rendered rows): if the profile shows the runner's rowsort is a significant slice of the 1000-row ORDER BY files, make render_values cheaper (e.g. precomputed key tuples, fast-path integer rendering, avoid re-splitting cells). This is strictly a harness-speed change: exact SQLLogicTest rowsort/valuesort semantics (rowsort sorts the rendered cell text rows lexicographically, valuesort sorts flattened values) must be preserved and what is compared must not change; add a check that the rendered output rows are byte-identical before/after on a sample. Report the split of time (runner vs engine) per file before/after and prioritize by measured profile share — if the harness rowsort is the larger slice, fixing it may do more than the engine sort.
3. Index probe path for IN/commute/random 1000-row shapes: index probe candidates capped at 64 (core.xsh probe_candidates) with full-scan fallback and sequential merge above 48 candidates; check whether the cap forces full scans on the 1000-row shapes and whether raising/adapting it (or sorted-needle probing) helps without hurting smaller tables; keep tiered probe correctness (membership, ordering, rowid dedup).
4. Stretch only: delete/10000's last 0.1% (22 records short on arm64) and delete/1000 on mac only if it falls out of the above (per-row delete path cost, e.g. space.put_page per delete, leaf reads).
Preserve differential correctness strictly: three-valued logic, collations, affinity, IN-subquery membership, row order and NULL placement, unique checks, statement atomicity (statement_atomicity_reference), corruption boundary (corruption_boundary_reference), record_fast_reference, all references/packs/differential/strict replays at zero differences. Extend dev/tractability/check.sh with a 1000-row ORDER BY/rowsort-shaped scenario (bench_slt already has shapes; add order/rowsort and IN/commute slices with calibrated budgets) and keep existing entries passing (profile.xsh, cli_delete_shape.xsh, bench_slt, bench_delete, corpus slices, references, differential, replay, packs, dml job). Record before/after numbers per query/record on named slices in commit messages. Do not touch docs/roadmap.md, docs/qualification.md, conformance/, dev/qualify/ (owned by qualify-full/qualify-resume). Check: sh dev/tractability/check.sh.

## catalog-cookie-limits

Correctness bug found by the exact-head 18d3a7e qualification run on linux-arm64: `slt:index/view/10000/slt_good_0` outcome `limited` (executed 10622, passed 10532, limited 90), detail `line 30160: statement ok failed: dirtying 0 more pages would exceed the limit of 1000 with 1709 already dirty | line 30163 ...`. `src/catalog/change.xsh` `bump_cookie(snapshot)` calls `space.set_schema_cookie(snapshot, next_cookie)` without a limits argument, so it falls back to `space.default_limits()` whose `dirty_pages` is 1000. On a connection opened with realistic limits (driver `driver_limits()` now dirty_pages 100000) whose snapshot overlay exceeds 1000 pages (the 10000-row view/10000 file: 1709 pages), the schema-cookie bump that every DDL change performs (DROP VIEW etc.) fails `ResourceLimit("dirty_pages")` once the overlay crosses 1000.

Fix: thread `limits` through `bump_cookie(snapshot, limits)` (and its caller `finish_change`) into `space.set_schema_cookie(snapshot, next_cookie, limits)`, like the other writers in catalog. Check no other `space.*`/`index_write.*`/`table_write.*` writer call omits limits (a scan found only this one; `read_header`/`new_database` do not take limits). Add `tests/catalog/cookie_limits_reference.xsh`: with a connection opened with driver-like limits (dirty_pages 100000), grow the overlay beyond 1000 pages (e.g. insert rows of a few KB through parameter binding or recursive CTE), CREATE VIEW then DROP VIEW must succeed and the schema must match SQLite 3.54.1 after the same DDL; negative control: with dirty_pages 500 the DROP VIEW returns ResourceLimit("dirty_pages") (so the test proves the limit is threaded, not bypassed); also assert the overlay really exceeded 1000 pages at the point of the DROP. Run the catalog references and add the new test to the unit check. Keep differential correctness: tests/catalog/* all pass, xsht check, purity, scope.

## perf-baseline

Locked until qualification is accepted. See the performance section of docs/hillclimb.md.

## perf-hill

Locked until perf-baseline is accepted. See the performance section of docs/hillclimb.md.

## adoption

Locked until perf-hill is accepted. Package the engine and propose real consumers on copied data. The owner decides on any use.
