# Typed work cutover

Open work is in [work/tickets](../work/tickets/), not the historical unit
ledger. The old selectors and their claim/land automation were removed. Review
reservations and holds before dispatch; the tickets do not grant a claim.
`make check-ledger` still validates the historical graph, and `dev/scope.sh`
checks a worker's paths against the ticket at the supplied base revision while
retaining the private-name audit. Its synthetic controls run with `sh tests/scope.sh`.

The source for this cutover is `3e1c0c8e8bac0175817bd4cc8f048344056bf769`.
The four non-landed rows map as follows:

| Prior unit | Ticket | Notes |
| --- | --- | --- |
| qualify-full | [XSQL-1](../work/tickets/XSQL-1.json) | Old row active; the later handoff reports no work in flight. Reconcile before dispatch. |
| perf-baseline | [XSQL-2](../work/tickets/XSQL-2.json) | Depends on exact-head C6 qualification. |
| perf-hill | [XSQL-3](../work/tickets/XSQL-3.json) | Depends on the qualified baseline. |
| adoption | [XSQL-4](../work/tickets/XSQL-4.json) | Copied-data readiness; production use is separately held by [XSQL-6](../work/tickets/XSQL-6.json). |

[XSQL-5](../work/tickets/XSQL-5.json) preserves the separate frozen-engine
owner choice in the qualification handoff. XSQL-7 through XSQL-9 capture
known DML, harness and auto-vacuum debt in the former roadmap results. Neither
owner decision has been answered. Landed and accepted rows remain historical
facts; no completed ticket or receipt is manufactured for them. The case
ledgers, baselines and qualification receipts are unchanged.

Rollback: restore `AGENTS.md`, `README.md`, `Makefile`, `conformance/units.tsv`,
`conformance/briefs.md`, `dev/ledger.awk`, `dev/scope.sh`, `dev/claim.sh`,
`dev/land.sh`, `docs/roadmap.md`, `docs/qualification.md`, `docs/coordinating.md`
and `docs/hillclimb.md` from that base and remove this document, `tests/scope.sh`
and `work/`. Recheck the original graph and claims before dispatch.
