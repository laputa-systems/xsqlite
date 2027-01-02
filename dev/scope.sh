#!/bin/sh
# Fails when HEAD changes a file outside the unit's paths, or adds text that must not be public.
# Ownership comes from BASE, so a branch cannot widen its own scope.
set -eu

UNIT=${1:?usage: scope.sh UNIT [BASE]}
BASE=${2:-origin/main}
cd "$(git rev-parse --show-toplevel)"
COMMON=$(git rev-parse --path-format=absolute --git-common-dir)
NAMES=$COMMON/info/private-names
[ -s "$NAMES" ] || { echo "scope: $NAMES is missing; it lists private names, one extended regular expression per line" >&2; exit 1; }
TMP=.work/tmp/scope
mkdir -p "$TMP"
case "$UNIT" in XSQL-[0-9]*) ;; *) echo "scope: expected XSQL ticket ID" >&2; exit 1 ;; esac
case "$UNIT" in *[!A-Z0-9-]*) echo "scope: invalid ticket ID" >&2; exit 1 ;; esac
git show "$BASE:work/tickets/$UNIT.json" > "$TMP/ticket.json"
git diff --no-renames --name-only "$BASE...HEAD" > "$TMP/paths"
[ -s "$TMP/paths" ] || { echo "scope: $UNIT changes nothing" >&2; exit 1; }
OWNS=$(jaq -er --arg unit "$UNIT" 'select(.ref.id == $unit) | .scope | map(rtrimstr("/")) | join(",")' "$TMP/ticket.json") || { echo "scope: $UNIT names no paths at $BASE" >&2; exit 1; }
awk -v unit="$UNIT" -v owns="$OWNS" '
    BEGIN { n = split(owns, path, ",") }
    { ok = 0; for (i = 1; i <= n; i++) if ($0 == path[i] || index($0, path[i] "/") == 1) ok = 1; if (!ok) { print "scope: " unit " may not change " $0; bad = 1 } }
    END { exit bad }' "$TMP/paths" >&2
git log -p --format='%B' "$BASE..HEAD" > "$TMP/log"
awk '!/^-/' "$TMP/log" > "$TMP/text"
refuse() {
    label=$1
    shift
    status=0
    grep -n "$@" "$TMP/text" >&2 || status=$?
    case "$status" in
        0) echo "scope: $label would become public" >&2; exit 1 ;;
        1) ;;
        *) echo "scope: the search for $label failed" >&2; exit 1 ;;
    esac
}
refuse "a personal path" -E '(/Users/|/home/)[a-z]'
refuse "a private name" -i -E -f "$NAMES"
echo "scope: $UNIT stays inside its paths"
