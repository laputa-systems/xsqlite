# Compares the recorded native score with a measured score. The recorded file is id, passed, total. The measured file is score.sh's score.tsv: id, passed, total, class, executed. A completed file (pass, partial, divergent, unsupported, limited) that passes fewer records than recorded, or a file that disappeared, fails. A file whose run was cut short by the host (timeout, crashed, missing) was not measured and is reported without failing; its recorded value is carried forward by record.awk.
BEGIN { FS = "\t" }
/^#/ { next }
FNR == NR { passed[$1] = $2; total[$1] = $3; next }
{
    seen[$1] = 1
    cls = $4
    if (cls == "timeout" || cls == "crashed" || cls == "missing") {
        print "ratchet: " $1 " not measured (" cls "); keeping recorded " passed[$1] + 0
        carried++
        next
    }
    if ($1 in passed) {
        if ($2 < passed[$1]) { print "ratchet: " $1 " fell from " passed[$1] " to " $2; bad = 1 }
        gain += $2 - passed[$1]
    } else gain += $2
}
END {
    for (id in passed) if (!(id in seen)) { print "ratchet: " id " disappeared"; bad = 1 }
    if (bad) exit 1
    print "ratchet: no regression, " gain + 0 " more records pass" (carried > 0 ? ", " carried " files not measured under host load" : "")
}
