# Fleet SQLite census

What the owner's projects use SQLite for, read statically from tracked source on 2026-12-24. It decides which features the engine must support.

This repository is public, so it lists only published commits of public repositories. Other consumers were counted when the dispositions were set. They appear only as `unlisted_use` in `features.tsv`: never add their names, paths, schema or SQL here.

| File | Contents |
|---|---|
| `projects.tsv` | The public projects and the exact commits read |
| `statements.tsv` | 1146 statements: location, kind, features and a short piece of the source line |
| `features.tsv` | 386 features: 237 required, 136 conditional, 13 excluded |
| `replay/` | One script per project with its schema and statement shapes and synthetic data |
| `verify.xsh` | Rechecks every statement against its commit and every use count |

- **required**: a consumer's production path needs it, or the roadmap names it.
- **conditional**: unused, or used only in tests. The engine refuses it until it is admitted.
- **excluded**: out of scope, always refused.

`verify.xsh ROOT` needs a clone of each project at `ROOT/<repository>`, for example `ROOT/joshuarli/boxes`.

## Limits

- Nothing was executed or traced. Statements assembled at run time are marked dynamic, and only their fixed text was read.
- No database file was opened, so page sizes, encodings and journal modes in use are unknown.
- Extraction looks for SQL keywords, so fragments that start with none can be missing.
- The replays are samples of the statements, not all of them.
- These public consumers were found but not inventoried: `joshuarli/extensions`, `laputa-systems/hickory-dns`, `joshuarli/kache`, `joshuarli/tansu`, `laputa-systems/smolvm`, `laputa-systems/smolith`, `laputa-systems/omlx`, `joshuarli/shadowdriver`, `joshuarli/porygon`, `joshuarli/iphone`, `joshuarli/syncthing`, `laputa-systems/stuff`, `laputa-systems/node-build`, `laputa-systems/bun-build`.
