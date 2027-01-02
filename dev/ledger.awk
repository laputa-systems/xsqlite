# Reads the unit ledger. It knows dependencies and ownership, never test results.
BEGIN {
    FS = "\t"
    while ((getline line < briefs) > 0) if (line ~ /^## /) { id = substr(line, 4); section[id] = 1 }
    close(briefs)
}
function err(s) { print "ledger error: " s > "/dev/stderr"; bad = 1 }
function visit(id,   a, n, i, d) {
    if (mark[id] == 1) { err("dependency cycle at " id); return }
    if (mark[id] == 2) return
    mark[id] = 1
    if (needs[id] != "-") {
        n = split(needs[id], a, ",")
        for (i = 1; i <= n; i++) { d = a[i]; if (!(d in states)) err(id " unknown dependency " d); else visit(d) }
    }
    mark[id] = 2
}
function done(id) { return states[id] == "landed" || states[id] == "accepted" }
function ready(id,   a, n, i) {
    if (needs[id] == "-") return 1
    n = split(needs[id], a, ",")
    for (i = 1; i <= n; i++) if (!done(a[i])) return 0
    return 1
}
function overlap(x, y,   a, b, n, m, i, j) {
    n = split(owns[x], a, ","); m = split(owns[y], b, ",")
    for (i = 1; i <= n; i++) for (j = 1; j <= m; j++) if (index(a[i], b[j]) == 1 || index(b[j], a[i]) == 1) return a[i]
    return ""
}
function clash(id,   i, path) {
    for (i = 1; i <= count; i++) if (ids[i] != id && states[ids[i]] == "active") { path = overlap(id, ids[i]); if (path != "") return ids[i] }
    return ""
}
/^#/ || NF == 0 { next }
{
    if (NF != 6 || $1 !~ /^[a-z][a-z0-9-]*$/ || $2 !~ /^(A|B|C|D|E|F|coordinator)$/ || $4 !~ /^(pending|active|blocked|landed|accepted)$/ || $3 == "" || $5 == "" || $6 == "") { err("invalid row " NR); next }
    if ($1 in states) { err("duplicate unit " $1); next }
    ids[++count] = $1; lanes[$1] = $2; needs[$1] = $3; states[$1] = $4; owns[$1] = $5; check[$1] = $6
}
END {
    if (count == 0) err("empty graph")
    for (i = 1; i <= count; i++) visit(ids[i])
    if (bad) exit 2
    for (i = 1; i <= count; i++) {
        id = ids[i]
        if (done(id) && !ready(id)) err(states[id] " unit has an unfinished dependency: " id)
        if (!done(id) && !(id in section)) err("no brief for " id " in " briefs)
        if (states[id] == "active" && clash(id) != "") err("active units " id " and " clash(id) " own the same path")
    }
    for (id in section) if (!(id in states)) err("brief for unknown unit " id)
    if (bad) exit 2
    if (mode != "check") { err("unknown mode " mode); exit 2 }
    print "Ledger valid: " count " units (historical evidence, not conformance)"
}
