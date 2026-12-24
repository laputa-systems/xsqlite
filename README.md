# xsqlite

An embedded SQLite-compatible database engine written in XSH. Tier 2 fleet dogfood, experimental until qualified. The goal is native implementation of the fleet's admitted relational workload, interoperable database files, and a rigorous correctness-first campaign—not a Turso clone or a distributed database.

Start with [roadmap](docs/roadmap.md), [agent contract](AGENTS.md), [hillclimb](docs/hillclimb.md), and [qualification](docs/qualification.md). Existing SQLite remains the production engine and behavioral oracle; no production migration is authorized.

Status: bootstrap planning only; no engine, conformance or performance claims. `make status`, `make next` and `make brief UNIT=...` inspect the initial campaign ledger; the roadmap specifies the remaining executable harness.

Original xsqlite work is licensed under [Apache-2.0](LICENSE) to the extent authorized by its copyright holders. Third-party inputs retain their own terms.
