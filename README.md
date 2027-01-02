# xsqlite

An embedded SQLite-compatible database engine written in XSH. Tier 2 fleet dogfood, experimental until qualified. The goal is native implementation of the fleet's admitted relational workload, interoperable database files, and a rigorous correctness-first campaign—not a Turso clone or a distributed database.

Start with [roadmap](docs/roadmap.md), [agent contract](AGENTS.md), [hillclimb](docs/hillclimb.md), and [qualification](docs/qualification.md). Existing SQLite remains the production engine and behavioral oracle; no production migration is authorized.

The engine executes SQL, but C6 qualification remains closed; see [qualification](docs/qualification.md). Open work is in [typed tickets](work/tickets/). Run `make setup` for the pinned tools. [docs/hillclimb.md](docs/hillclimb.md) explains how to work on a unit.

Original xsqlite work is licensed under [Apache-2.0](LICENSE) to the extent authorized by its copyright holders. Third-party inputs retain their own terms.
