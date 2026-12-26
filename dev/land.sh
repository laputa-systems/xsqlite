#!/bin/sh
# Coordinator only, after reading the whole diff: merges hill/UNIT into main if every check passes on the merged tree.
set -eu

UNIT=${1:?usage: land.sh UNIT}
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
PRIMARY=$(dirname -- "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")
WT=$PRIMARY/.work/wt/land-$UNIT
cd "$ROOT"
git fetch -q --prune origin
BASE=$(git rev-parse origin/main)
git rev-parse -q --verify "origin/hill/$UNIT" >/dev/null || { echo "land: no branch hill/$UNIT on origin" >&2; exit 1; }
git worktree add -q --detach "$WT" "$BASE"
trap 'git -C "$PRIMARY" worktree remove --force "$WT"' EXIT
trap 'exit 1' HUP INT TERM
cd "$WT"
sh dev/setup.sh
cp dev/scope.sh .work/tmp/scope-base.sh
git merge -q --no-ff -m "chore($UNIT): merge hill/$UNIT" "origin/hill/$UNIT" || { echo "land: conflict with main; the worker must merge main first" >&2; exit 1; }
sh .work/tmp/scope-base.sh "$UNIT" "$BASE"
make unit UNIT="$UNIT"
make ratchet
awk -v unit="$UNIT" 'BEGIN { FS = OFS = "\t" } $1 == unit { $4 = "landed" } { print }' conformance/units.tsv > conformance/units.tsv.new
mv conformance/units.tsv.new conformance/units.tsv
make check-ledger
awk -f dev/conformance/record.awk conformance/native.tsv .work/conformance/score.tsv > conformance/native.tsv.new
mv conformance/native.tsv.new conformance/native.tsv
git add conformance/units.tsv conformance/native.tsv
if git diff --cached --quiet; then
    git commit -q --allow-empty -m "chore($UNIT): record the unit as landed" -m "Its check, the native tests, the purity audit and the score ratchet passed on the merged tree."
else
    git commit -q -m "chore($UNIT): record the unit as landed" -m "Its check, the native tests, the purity audit and the score ratchet passed on the merged tree."
fi
git push origin "HEAD:refs/heads/main"
echo "land: $UNIT is on main at $(git rev-parse --short HEAD)"
