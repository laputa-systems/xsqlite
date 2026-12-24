# Fleet SQLite census

What the owner's public projects use SQLite for, read statically from tracked source and extended with runtime evidence on 2026-12-24. It decides which features the engine must support.

This repository is public, so it lists only published commits of public repositories. Other consumers were counted when the dispositions were set. They appear only as `unlisted_use` in `features.tsv`: never add their names, paths, schema or SQL here.

| File | Contents |
|---|---|
| `projects.tsv` | The public projects and the exact commits read |
| `statements.tsv` | 1424 static statements: location, kind, features and a short piece of the source line |
| `features.tsv` | 392 features: 243 required, 136 conditional, 13 excluded |
| `runtime.tsv` | One row per public consumer: commit, method (`traced`, `replayed`, `not_run`), reason, statement shape count and database settings of created files |
| `trace_statements.tsv` | Distinct runtime statement shapes with literals removed, and their feature classes |
| `replay/` | One script per original project with its schema and statement shapes and synthetic data |
| `verify.xsh` | Rechecks static statements against their commits, every use count, runtime rows, and trace shapes |

- **required**: a consumer's production path needs it, or the roadmap names it.
- **conditional**: unused, or used only in tests. The engine refuses it until it is admitted.
- **excluded**: out of scope, always refused.

`verify.xsh ROOT` needs a clone of each project at `ROOT/<repository>`, for example `ROOT/joshuarli/boxes`.

## Runtime evidence

`runtime.tsv` and `trace_statements.tsv` are feature classes and statement shapes, not conformance cases. No live or private database was opened. Each public consumer was cloned locally under scratch, with `HOME`, `XDG_*` and `TMPDIR` pointing at scratch.

- **traced**: the consumer's own storage code ran and its SQL was captured with `sqlite3_trace_v2`, a driver hook or the driver logger. Traced: `extensions` (letterboxd store), `omlx`, `porygon`, `node-build` (fixture) and `bun-build` (fixture).
- **replayed**: dependencies were not installed or cached, or the driver has no trace hook. The consumer's tracked schema and statements were replayed through the host reference SQLite 3.54.0 with `.trace`. Replayed: `boxes`, `laputa`, `stats`, `tinysentry`, `hickory-dns`, `kache`, `tansu`, `smolvm`, `shadowdriver`, `iphone`, `syncthing` and `stuff`. `extensions` also replayed its x-archive, x-discovery and instagram stores because the Effect dependency is not cached.
- **not_run**: `xfx` has no SQLite usage in tracked HEAD. `smolith` uses SQLite only in the retired historical benchmark under `benchmarks/twelve-dollar`, whose tracked source has queries but no schema (the schema lives outside the repository).

The public consumers previously listed as found but not inventoried (`joshuarli/extensions`, `laputa-systems/hickory-dns`, `joshuarli/kache`, `joshuarli/tansu`, `laputa-systems/smolvm`, `laputa-systems/smolith`, `laputa-systems/omlx`, `joshuarli/shadowdriver`, `joshuarli/porygon`, `joshuarli/iphone`, `joshuarli/syncthing`, `laputa-systems/stuff`, `laputa-systems/node-build`, `laputa-systems/bun-build`) are now inventoried in `projects.tsv`, `statements.tsv` and `features.tsv` and have runtime rows.

## Limits

- Static extraction looks for SQL keywords, so fragments that start with none can be missing. Statements assembled at run time are marked dynamic, and only their fixed text was read.
- The replays are samples of the statements, not all of them. Runtime traces cover the synthetic operations driven; they are not exhaustive executions of every consumer path.
- Database settings were read from the synthetic file each replay or driver created with the reference SQLite, not from a production file. Several consumers keep more than one database: `extensions` has separate store files; `smolvm` has a state database and a transient auxiliary queue database; `porygon` writes a shard database and an openings catalog; `tansu` auth/catalog and `syncthing` main/folder schemas were combined into one synthetic replay file. `tinysentry` operates on an external Taskbroker store and creates no owned file. `iphone` only opens copied read-only device databases, so its evidence uses a synthetic schema. `bun-build` runs an in-memory fixture, so its file settings are replay defaults.
- Schema format is the SQLite file header schema format number (4 for every created file). Page size is 4096 and encoding UTF-8 everywhere. Compile options relied on are `ENABLE_FTS5` for `extensions` and `node-build`, and no non-core option for the others. `syncthing` uses `application_id` 1398041966 (`STmn`), `instagram` uses 1145850183 (`0x444c4947`), and `omlx` and `syncthing` use incremental auto-vacuum. `syncthing` OpenForMigration and `smolvm`'s auxiliary queue use unsafe journal/synchronous modes transiently; the replay file headers show the persistent mode.
- Virtual tables seen: `films_fts` (FTS5) in `extensions` and `passages` (FTS5) in `node-build`. Both omit a `TOKENIZE` clause, so they rely on the default unicode61 tokenizer. WITHOUT ROWID and STRICT tables appear in `extensions`, `stats`, `kache`, `tansu`, `smolvm`, `omlx`, `porygon`, `syncthing` and `node-build`; `syncthing` combines `STRICT` with `WITHOUT ROWID`.
- `trace_statements.tsv` reduces each captured statement by collapsing whitespace and replacing literals and bound parameters with `?`. Trigger bodies traced by `sqlite3_trace_v2` are included with their comments stripped.

## Runtime findings

Six features were added for runtime-only classes: `analyze`, `pragma-auto-vacuum-incremental`, `pragma-incremental-vacuum`, `pragma-legacy-alter-table`, `pragma-optimize` and `strict-without-rowid`.

Features seen at run time that the original static reading missed (62): analyze, api-schema-inspection, autoincrement, begin, begin-deferred, collate-binary, column-type-blob, cte, fk-action-cascade, fn-distinct-aggregate, fn-group_concat, fn-json_set, fn-lower, fn-printf, fn-randomblob, fn-sqlite_version, fn-strftime, fts5, fts5-bm25, fts5-match, fts5-tokenize-unicode61, fts5-unindexed, glob, journal-mode-delete, journal-mode-off, json-operator-arrow2, pragma-application-id, pragma-auto-vacuum, pragma-auto-vacuum-incremental, pragma-busy-timeout-5000, pragma-busy-timeout-query, pragma-foreign-key-check, pragma-foreign-keys-off, pragma-foreign-keys-query, pragma-incremental-vacuum, pragma-integrity-check, pragma-journal-mode-delete, pragma-journal-mode-off, pragma-journal-mode-query, pragma-journal-size-limit, pragma-legacy-alter-table, pragma-mmap-size, pragma-optimize, pragma-query-only, pragma-quick-check, pragma-synchronous-extra, pragma-synchronous-off, pragma-synchronous-query, pragma-temp-store, pragma-user-version-set, pragma-wal-autocheckpoint, pragma-wal-autocheckpoint-0, pragma-wal-autocheckpoint-1000, sqlite-sequence, strict-without-rowid, table-alter-rename, vacuum, value-class-blob, value-class-integer, value-class-real, value-class-text, virtual-table.

Dispositions that look wrong without changing any required feature:

- `table-alter-rename` is conditional but boxes' production migrations run `ALTER TABLE operations RENAME TO old_operations`.
- `fts5-unindexed` is conditional but `extensions` and `node-build` create FTS5 tables with `UNINDEXED` columns.
- `fn-strftime` is conditional but shadowdriver's production schema defaults use `strftime`.
- `fn-distinct-aggregate` is conditional but tinysentry's verification query uses `count(DISTINCT id)`.
- `pragma-auto-vacuum`, `pragma-journal-size-limit`, `pragma-temp-store`, `pragma-mmap-size` and `pragma-query-only` are conditional but used by omlx, syncthing, kache or smolvm.
- `journal-mode-off`, `pragma-journal-mode-off` and `pragma-synchronous-off` are excluded but syncthing's bulk migration mode and smolvm's auxiliary queue set them explicitly.
