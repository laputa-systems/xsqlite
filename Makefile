# Planning bootstrap, not engine qualification.
XSHT ?= .work/tools/xsht
XSH ?= .work/tools/xsh
.PHONY: probes oracle controls interop differential check check-ledger status next brief
probes:
	sh dev/probes/run.sh
oracle:
	sh dev/oracle/build.sh
controls: oracle
	sh tests/controls/run.sh
interop:
	$(XSH) tests/storage/interop.xsh
	$(XSH) tests/storage/reference_edges.xsh
	$(XSH) tests/storage/tree/shapes.xsh
	$(XSH) tests/storage/tree/reference.xsh
differential:
	$(XSH) tests/sql/differential.xsh
	$(XSH) tests/sql/roundtrip.xsh
	$(XSH) tests/rel/differential.xsh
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
