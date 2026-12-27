#!/bin/sh
# Builds conformance/qualification.tsv from the host receipts in a receipts
# directory. One row per receipt present, in canonical host order.
set -eu

RECEIPTS=${1:?usage: summarize.sh RECEIPTS_DIR SUMMARY_FILE}
SUMMARY=${2:?usage: summarize.sh RECEIPTS_DIR SUMMARY_FILE}
HOSTS="macos-arm64 linux-amd64 linux-arm64"

mkdir -p "$(dirname -- "$SUMMARY")"
TMP="$SUMMARY.tmp.$$"
printf '# host\tcommit\tresult\tcorpus_files\tcorpus_records\tpacks\tcampaigns\treplays\tfreeze\tnote\n' > "$TMP"
for host in $HOSTS; do
    receipt="$RECEIPTS/$host.tsv"
    [ -f "$receipt" ] || continue
    awk -F '\t' -v host="$host" '
        function ok(key) {
            return (key in f) && (f[key] ~ /^pass($|[ ])/)
        }
        function value(key) {
            return (key in f) ? f[key] : ""
        }
        {
            key = $1
            val = substr($0, length($1) + 2)
            f[key] = val
        }
        END {
            split("check_check check_pure check_controls check_interop check_differential check_conformance check_corpus check_packs check_crash_campaign check_wal_campaign check_replays check_freeze", checks, " ")
            failed = ""
            for (i = 1; i <= 12; i++) {
                if (!ok(checks[i])) {
                    failed = failed (failed == "" ? "" : ",") checks[i]
                }
            }
            if (failed == "") failed = "none"
            corpus_files = (value("corpus_pass") + 0 + value("corpus_zero_record") + 0) "/" value("corpus_files")
            corpus_records = value("corpus_records_passed") "/" value("corpus_records_total")
            packs = value("packs_pass") "/" value("packs_total")
            campaigns = (ok("check_crash_campaign") && ok("check_wal_campaign")) ? "pass" : "fail"
            replays = ok("check_replays") ? "pass" : "fail"
            freeze = ok("check_freeze") ? "pass" : "fail"
            note = "failed_checks=" failed " corpus_files=" corpus_files " corpus_records=" corpus_records " packs=" packs " zero_record=" value("corpus_zero_record")
            result = value("result")
            if (result == "") result = "fail"
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", host, value("commit"), result, corpus_files, corpus_records, packs, campaigns, replays, freeze, note
        }
    ' "$receipt" >> "$TMP"
done
mv "$TMP" "$SUMMARY"
