# Planning bootstrap, not engine qualification.
.PHONY: check-ledger status next brief
check-ledger:
	@awk -v mode=check -f dev/ledger.awk conformance/units.tsv
status:
	@awk -v mode=status -f dev/ledger.awk conformance/units.tsv
next:
	@awk -v mode=next -f dev/ledger.awk conformance/units.tsv
brief:
	@awk -v mode=brief -v unit="$(UNIT)" -f dev/ledger.awk conformance/units.tsv
