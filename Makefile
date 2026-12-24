# Planning bootstrap, not engine qualification.
XSHT ?= .work/tools/xsht
.PHONY: probes oracle controls check check-ledger status next brief
probes:
	sh dev/probes/run.sh
oracle:
	sh dev/oracle/build.sh
controls: oracle
	sh tests/controls/run.sh
check: check-ledger
	$(XSHT) check src tests
	$(XSHT) test
check-ledger:
	@awk -v mode=check -f dev/ledger.awk conformance/units.tsv
status:
	@awk -v mode=status -f dev/ledger.awk conformance/units.tsv
next:
	@awk -v mode=next -f dev/ledger.awk conformance/units.tsv
brief:
	@awk -v mode=brief -v unit="$(UNIT)" -f dev/ledger.awk conformance/units.tsv
