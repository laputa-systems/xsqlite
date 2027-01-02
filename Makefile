TOOLS := $(CURDIR)/.work/tools
XSHT ?= $(TOOLS)/xsht
XSH ?= $(TOOLS)/xsh
LEDGER = awk -v briefs=conformance/briefs.md -f dev/ledger.awk
.PHONY: setup probes oracle controls interop differential conformance check pure score ratchet partitions qualify qualify-check qualify-gate check-ledger
setup:
	sh dev/setup.sh
probes:
	sh dev/probes/run.sh
oracle:
	sh dev/oracle/build.sh
controls:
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
conformance:
	sh tests/conformance/run.sh
check: check-ledger
	$(XSHT) check src tests dev/conformance dev/qualify
	$(XSHT) test
pure:
	$(XSH) dev/conformance/purity.xsh
score:
	sh dev/conformance/score.sh
ratchet: score
	awk -f dev/conformance/ratchet.awk conformance/native.tsv .work/conformance/score.tsv
partitions:
	sh dev/conformance/partitions.sh
qualify:
	sh dev/qualify/run.sh
qualify-check:
	$(XSH) dev/qualify/check.xsh
qualify-gate:
	$(XSH) dev/qualify/gate.xsh
check-ledger:
	@$(LEDGER) -v mode=check conformance/units.tsv
	@sh tests/scope.sh
