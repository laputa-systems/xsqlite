#!/bin/sh
# Fails when HEAD changes a file outside the unit's paths, or adds text that must not be public.
set -eu

UNIT=${1:?usage: scope.sh UNIT [BASE]}
BASE=${2:-origin/main}
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
COMMON=$(git rev-parse --path-format=absolute --git-common-dir)
NAMES=$COMMON/info/private-names
OWNS=$(awk -v mode=field -v field=owns -v unit="$UNIT" -v briefs=conformance/briefs.md -f dev/ledger.awk conformance/units.tsv)
git diff --name-only "$BASE...HEAD" | awk -v unit="$UNIT" -v owns="$OWNS" '
    BEGIN { n = split(owns, path, ",") }
    { ok = 0; for (i = 1; i <= n; i++) if (index($0, path[i]) == 1) ok = 1; if (!ok) { print "scope: " unit " may not change " $0; bad = 1 } }
    END { exit bad }' >&2
[ -s "$NAMES" ] || { echo "scope: $NAMES is missing; it lists private names, one extended regular expression per line" >&2; exit 1; }
mkdir -p .work/tmp
git log -p --format='%B' "$BASE..HEAD" > .work/tmp/scope.diff
if grep -n -E '^[+ ]?.*(/Users/|/home/)[a-z]' .work/tmp/scope.diff | grep -v '^[0-9]*:-' >&2; then echo "scope: a personal path would become public" >&2; exit 1; fi
if grep -n -i -E -f "$NAMES" .work/tmp/scope.diff | grep -v '^[0-9]*:-' >&2; then echo "scope: a private name would become public" >&2; exit 1; fi
echo "scope: $UNIT stays inside its paths"
