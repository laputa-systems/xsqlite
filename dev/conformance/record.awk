# Writes the recorded native score from a measured score. The measured file is score.tsv: id, passed, total, class, executed. A completed run (pass, partial, divergent, unsupported, limited) records what it measured, even when lower than before (the ratchet reports the drop). A file that did not complete because of the host (timeout, crashed, missing) keeps its previously recorded value, because it was not measured; a file with no previous record is written as 0 of its manifest total.
BEGIN { FS = OFS = "\t" }
FNR == NR {
    if ($0 !~ /^#/) { old_passed[$1] = $2; old_total[$1] = $3; order[++n] = $1 }
    next
}
/^#/ { next }
{
    id = $1
    if (!(id in new_total)) { new_order[++m] = id }
    new_total[id] = $3
    cls = $4
    if (cls == "timeout" || cls == "crashed" || cls == "missing") {
        if (id in old_passed) {
            new_passed[id] = old_passed[id]
            print "record: " id " " cls ", keeping recorded " old_passed[id] " of " $3 > "/dev/stderr"
            carried++
        } else {
            new_passed[id] = 0
            print "record: " id " " cls " with no earlier record, recording 0 of " $3 > "/dev/stderr"
        }
    } else {
        new_passed[id] = $2
    }
}
END {
    for (i = 1; i <= m; i++) print new_order[i], new_passed[new_order[i]] + 0, new_total[new_order[i]]
    for (i = 1; i <= n; i++) {
        id = order[i]
        if (!(id in new_total)) { print id, old_passed[id], old_total[id] }
    }
    if (carried > 0) print "record: " carried " files carried forward" > "/dev/stderr"
}
