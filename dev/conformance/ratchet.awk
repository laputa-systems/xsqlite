# Compares the recorded native score with a new one. A drop or a missing file fails.
BEGIN { FS = "\t" }
/^#/ { next }
FNR == NR { passed[$1] = $2; total[$1] = $3; next }
{ seen[$1] = 1; if ($1 in passed) { if ($2 < passed[$1]) { print "ratchet: " $1 " fell from " passed[$1] " to " $2; bad = 1 } gain += $2 - passed[$1] } else gain += $2 }
END {
    for (id in passed) if (!(id in seen)) { print "ratchet: " id " disappeared"; bad = 1 }
    if (bad) exit 1
    print "ratchet: no regression, " gain + 0 " more records pass"
}
