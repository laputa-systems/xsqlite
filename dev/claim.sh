#!/bin/sh
# Claims a ready unit: creates origin/hill/UNIT, which fails if another worker has it, and a worktree for it.
set -eu

UNIT=${1:?usage: claim.sh UNIT}
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
PRIMARY=$(dirname -- "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")
WT=$PRIMARY/.work/wt/$UNIT
cd "$ROOT"
git fetch -q --prune origin
mkdir -p .work/tmp
git show origin/main:conformance/units.tsv > .work/tmp/claim-units.tsv
git show origin/main:conformance/briefs.md > .work/tmp/claim-briefs.md
READY=$(awk -v mode=field -v field=ready -v unit="$UNIT" -v briefs=.work/tmp/claim-briefs.md -f dev/ledger.awk .work/tmp/claim-units.tsv)
[ "$READY" = yes ] || { echo "claim: $UNIT is not ready on origin/main, or an active unit owns its files" >&2; exit 1; }
[ ! -e "$WT" ] || { echo "claim: $WT already exists" >&2; exit 1; }
git push -q --force-with-lease="refs/heads/hill/$UNIT:" origin "origin/main:refs/heads/hill/$UNIT" || { echo "claim: hill/$UNIT is already claimed" >&2; exit 1; }
git worktree add -q -b "hill/$UNIT" "$WT" origin/main || { echo "claim: hill/$UNIT is claimed on origin but its worktree failed; fix the cause, then: git worktree add -B hill/$UNIT $WT origin/hill/$UNIT" >&2; exit 1; }
sh "$WT/dev/setup.sh"
echo "claim: $UNIT at $WT; the coordinator now sets its state to active"
