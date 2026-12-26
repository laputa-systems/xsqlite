# Fleet SQLite census

What the owner's public projects use SQLite for, read statically from tracked source and extended with runtime evidence on 2026-12-25. It decides which features the engine must support.

This repository is public, so it lists only published commits of public repositories. Other consumers were counted when the dispositions were set. They appear only as `unlisted_use` in `features.tsv`: never add their names, paths, schema or SQL here.

| File | Contents |
|---|---|
| `projects.tsv` | The public projects and the exact commits read |
| `statements.tsv` | 1424 static statements: location, kind, features and a short piece of the source line |
| `features.tsv` | 392 features: 255 required, 127 conditional, 10 excluded |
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

- **traced**: the consumer's own storage code ran and its SQL was captured with `sqlite3_trace_v2`, a driver hook or the driver logger. Traced: `boxes` (engine, operations and jobs tests through a scratch copy wrapping each SqliteDb call), `bun-build` (fixture), `extensions` (all node:sqlite stores through the vitest suites), `kache` (kache-store unit tests through a rusqlite trace hook on a scratch copy), `node-build` (fixture), `omlx`, `porygon`, `shadowdriver` (pytest with a Python sqlite3 trace hook), `stats` (cloudflare node tests with a node:sqlite driver hook), `stuff` (worker coordinator driven with a node:sqlite hook against a synthetic S3 fixture) and `tinysentry` (receipts tests through the xsh harness with a sqlite3 CLI shim).
- **replayed**: dependencies were not installed or cached, or the driver has no trace hook. The consumer's tracked schema and statements were replayed through the host reference SQLite 3.54.0 with `.trace`. Replayed: `hickory-dns`, `iphone`, `laputa`, `smolvm`, `syncthing` and `tansu`. `iphone` only opens copied read-only device databases, so its evidence uses a synthetic schema.
- **not_run**: `xfx` has no SQLite usage in tracked HEAD. `smolith` uses SQLite only in the retired historical benchmark under `benchmarks/twelve-dollar`, whose tracked source has queries but no schema (the schema lives outside the repository).

The public consumers previously listed as found but not inventoried (`joshuarli/extensions`, `laputa-systems/hickory-dns`, `joshuarli/kache`, `joshuarli/tansu`, `laputa-systems/smolvm`, `laputa-systems/smolith`, `laputa-systems/omlx`, `joshuarli/shadowdriver`, `joshuarli/porygon`, `joshuarli/iphone`, `joshuarli/syncthing`, `laputa-systems/stuff`, `laputa-systems/node-build`, `laputa-systems/bun-build`) are now inventoried in `projects.tsv`, `statements.tsv` and `features.tsv` and have runtime rows.

## Limits

- Static extraction looks for SQL keywords, so fragments that start with none can be missing. Statements assembled at run time are marked dynamic, and only their fixed text was read.
- The replays are samples of the statements, not all of them. Runtime traces cover the synthetic operations driven; they are not exhaustive executions of every consumer path. `boxes` was traced from a scratch copy that wraps its XSH `SqliteDb` calls before delegating, `kache` from a scratch copy with a `rusqlite` `trace_v2` hook on its connections, and `tinysentry` from its receipts tests run through the XSH harness with a `sqlite3` CLI shim.
- Database settings were read from the synthetic file each replay or driver created with the reference SQLite, not from a production file. Several consumers keep more than one database: `extensions` has separate store files; `smolvm` has a state database and a transient auxiliary queue database; `porygon` writes a shard database and an openings catalog; `tansu` auth/catalog and `syncthing` main/folder schemas were combined into one synthetic replay file. `stuff` creates one file per coordinator (`coordinators/{cargo,mirror,npm,oci,pypi}.sqlite`), all with the same schema and WAL settings. `tinysentry` operates on an external Taskbroker store; its trace comes from the synthetic receipt databases its tests create, and it owns no production file. `iphone` only opens copied read-only device databases, so its evidence uses a synthetic schema. `bun-build` runs an in-memory fixture, so its file settings are replay defaults.
- Schema format is the SQLite file header schema format number (4 for every created file). Page size is 4096 and encoding UTF-8 everywhere. Compile options relied on are `ENABLE_FTS5` for `extensions` and `node-build`, and no non-core option for the others. `syncthing` uses `application_id` 1398041966 (`STmn`), `instagram` uses 1145850183 (`0x444c4947`), and `omlx` and `syncthing` use incremental auto-vacuum. `syncthing` OpenForMigration and `smolvm`'s auxiliary queue use unsafe journal/synchronous modes transiently; the replay file headers show the persistent mode.
- Virtual tables seen: `films_fts` (FTS5) in `extensions` and `passages` (FTS5) in `node-build`. Both omit a `TOKENIZE` clause, so they rely on the default unicode61 tokenizer. WITHOUT ROWID and STRICT tables appear in `extensions`, `stats`, `kache`, `tansu`, `smolvm`, `omlx`, `porygon`, `syncthing` and `node-build`; `syncthing` combines `STRICT` with `WITHOUT ROWID`.
- `trace_statements.tsv` reduces each captured statement by collapsing whitespace and replacing literals and bound parameters with `?`. Trigger bodies traced by `sqlite3_trace_v2` are included with their comments stripped.

## Runtime findings

Six features were added for runtime-only classes: `analyze`, `pragma-auto-vacuum-incremental`, `pragma-incremental-vacuum`, `pragma-legacy-alter-table`, `pragma-optimize` and `strict-without-rowid`.

Features seen at run time that the original static reading missed (43): analyze, autoincrement, begin-exclusive, collate-binary, column-type-blob, cte, fk-action-cascade, fn-abs, fn-distinct-aggregate, fn-group_concat, fn-julianday, fn-lower, fn-printf, fn-randomblob, fn-strftime, fts5-bm25, fts5-match, fts5-unindexed, glob, journal-mode-off, pragma-application-id, pragma-busy-timeout-query, pragma-cache-size--65536, pragma-foreign-key-check, pragma-foreign-keys-off, pragma-foreign-keys-query, pragma-journal-mode-off, pragma-journal-mode-query, pragma-legacy-alter-table, pragma-mmap-size, pragma-optimize, pragma-quick-check, pragma-synchronous-extra, pragma-synchronous-off, pragma-synchronous-query, pragma-temp-store, pragma-wal-autocheckpoint-1000, sqlite-sequence, strict-without-rowid, table-alter-rename, vacuum, value-class-blob, value-class-real

Dispositions corrected after the runtime census: `table-alter-rename`, `fn-strftime`, `fn-distinct-aggregate`, `pragma-auto-vacuum`, `pragma-journal-size-limit`, `pragma-temp-store`, `pragma-mmap-size`, `pragma-query-only`, `journal-mode-off`, `pragma-journal-mode-off` and `pragma-synchronous-off` are now `required`; `fts5-unindexed` was already `required` and its reason now names `extensions` and `node-build`, keeping its `unlisted_use` flag because a consumer not listed here also uses it. The private census finished separately: its three consumers were all traced on synthetic scratch databases, and the runtime evidence made `pragma-foreign-keys-query` required and marked additional `unlisted_use` features; its traces remain only in the private census repository.
