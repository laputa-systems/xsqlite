TOOLS := $(CURDIR)/.work/tools
XSHT ?= $(TOOLS)/xsht
XSH ?= $(TOOLS)/xsh
LEDGER = awk -v briefs=conformance/briefs.md -f dev/ledger.awk
.PHONY: setup probes oracle controls interop differential conformance check pure unit score ratchet partitions qualify qualify-check qualify-gate check-ledger status next brief claim land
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
unit: check pure
	@command=$$($(LEDGER) -v mode=field -v field=check -v unit="$(UNIT)" conformance/units.tsv) && \
	echo "unit $(UNIT): $$command" && PATH="$(TOOLS):$$PATH" sh -c "$$command" && echo "unit $(UNIT): passed"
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
status:
	@$(LEDGER) -v mode=status conformance/units.tsv
	@awk -F '\t' '!/^#/ { p += $$2; t += $$3 } END { printf "Native score: %d of %d records in the smoke corpus and packs\n", p, t }' conformance/native.tsv
next:
	@git fetch -q --prune origin && claims=$$(git for-each-ref --format='%(refname:lstrip=4)' refs/remotes/origin/hill) && claims=$$(echo $$claims) && \
	$(LEDGER) -v mode=next -v claims="$$claims" conformance/units.tsv
brief:
	@$(LEDGER) -v mode=brief -v unit="$(UNIT)" conformance/units.tsv
claim:
	sh dev/claim.sh "$(UNIT)"
land:
	sh dev/land.sh "$(UNIT)"
