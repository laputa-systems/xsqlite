# Portable planning bootstrap. No test scores, claims or performance gates.
BEGIN { FS = "\t" }
function err(s) { print "ledger error: " s > "/dev/stderr"; bad=1 }
function visit(id,   a,n,i,d) {
    if (mark[id]==1) { err("dependency cycle at " id); return }
    if (mark[id]==2) return
    mark[id]=1
    if (needs[id]!="-") {
        n=split(needs[id],a,",")
        for(i=1;i<=n;i++) { d=a[i]; if (!(d in states)) err(id " unknown dependency " d); else visit(d) }
    }
    mark[id]=2
}
function ready(id,   a,n,i) {
    if (needs[id]=="-") return 1
    n=split(needs[id],a,",")
    for(i=1;i<=n;i++) if(states[a[i]]!="accepted") return 0
    return 1
}
/^#/ || NF==0 { next }
{
    if(NF!=6 || $1 !~ /^[a-z][a-z0-9-]*$/ || $2 !~ /^(A|B|C|D|E|F|coordinator)$/ || $4 !~ /^(pending|active|blocked|accepted)$/ || $3=="" || $5=="" || $6=="") {err("invalid row " NR); next}
    if($1 in states) {err("duplicate unit " $1); next}
    ids[++count]=$1; lanes[$1]=$2; needs[$1]=$3; states[$1]=$4; owns[$1]=$5; proof[$1]=$6
}
END {
    if(count==0) err("empty graph")
    for(i=1;i<=count;i++) visit(ids[i])
    if(bad) exit 2
    for(i=1;i<=count;i++) {id=ids[i]; if(states[id]=="accepted" && !ready(id)) err("accepted unit has unmet dependency: " id)}
    if(bad) exit 2
    if(mode=="check") {print "Ledger graph valid: " count " units (not conformance)"; exit}
    if(mode=="brief") {
        if(!(unit in states)) {err("unknown UNIT " unit); exit 2}
        print "Unit: " unit "\nLane: " lanes[unit] "\nNeeds: " needs[unit] "\nState: " states[unit] "\nOwns: " owns[unit] "\nRequired proof: " proof[unit]
        print "Read AGENTS.md, docs/hillclimb.md, docs/qualification.md. Planning only; no claim or acceptance created."
        exit
    }
    for(i=1;i<=count;i++) {id=ids[i]; totals[states[id]]++; if(mode=="next" && states[id]=="pending" && ready(id)) print id "\t" lanes[id] "\t" proof[id]}
    if(mode=="status") printf "Planning units: %d accepted, %d active, %d blocked, %d pending; native test score unavailable.\n",totals["accepted"],totals["active"],totals["blocked"],totals["pending"]
}
