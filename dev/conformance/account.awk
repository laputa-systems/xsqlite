# Aggregates a conformance run against the expected manifest. The first input is the manifest (id, total records); the second is the concatenated driver report. Every manifest id gets exactly one row: a missing report row is class missing, a file that stopped early keeps only the records it actually passed, and the denominator comes from the manifest, never from the report.
BEGIN { FS = OFS = "\t" }
FNR == NR {
    if ($0 !~ /^#/ && NF >= 2) {
        total[$1] = $2 + 0
        order[++n] = $1
    }
    next
}
$0 !~ /^#/ && NF >= 12 && $6 != "not-run" {
    id = $1
    outcome[id] = $6
    executed[id] = $7 + 0
    skipped[id] = $8 + 0
    passed[id] = $9 + 0
    unsupported[id] = $10 + 0
    divergent[id] = $11 + 0
    limited[id] = $12 + 0
}
END {
    print "# id\tpassed\ttotal\tclass\texecuted"
    for (i = 1; i <= n; i++) {
        id = order[i]
        if (!(id in outcome)) {
            print id, 0, total[id], "missing", 0
            continue
        }
        o = outcome[id]
        terminal = (o == "pass" || o == "divergent" || o == "limited" || o == "unsupported") && executed[id] > 0
        p = terminal ? passed[id] : 0
        if (p > total[id]) p = total[id]
        if (o == "pass" && executed[id] + skipped[id] < total[id]) o = "partial"
        print id, p, total[id], o, executed[id]
    }
}
