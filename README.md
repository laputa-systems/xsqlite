# xsqlite

An embedded SQLite-compatible database engine written in XSH. Tier 2 fleet dogfood, experimental until qualified. The goal is native implementation of the fleet's admitted relational workload, interoperable database files, and a rigorous correctness-first campaign—not a Turso clone or a distributed database.

Start with [roadmap](docs/roadmap.md), [agent contract](AGENTS.md), [hillclimb](docs/hillclimb.md), and [qualification](docs/qualification.md). Existing SQLite remains the production engine and behavioral oracle; no production migration is authorized.

Status: storage reading, the SQL parser and value semantics exist and are checked against SQLite, but no statement runs yet. Run `make setup`, then `make status` and `make next`. [docs/hillclimb.md](docs/hillclimb.md) explains how to work on a unit.

Original xsqlite work is licensed under [Apache-2.0](LICENSE) to the extent authorized by its copyright holders. Third-party inputs retain their own terms.
