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
python3 - "$UNIT" "$TMP/ticket.json" "$TMP/paths" <<'PYCODE'
import json, pathlib, sys
unit, ticket, paths = sys.argv[1:]
record = json.loads(pathlib.Path(ticket).read_text())
if record.get("ref") != {"repo": "laputa-systems/xsqlite", "id": unit}:
    sys.exit("scope: ticket reference mismatch")
scopes = record.get("scope")
if not isinstance(scopes, list) or not scopes or any(not isinstance(s, str) or not s or s.startswith("/") or ".." in s.split("/") for s in scopes):
    sys.exit("scope: invalid ticket scope")
for path in pathlib.Path(paths).read_text().splitlines():
    if not any(path == s.rstrip("/") or path.startswith(s.rstrip("/") + "/") for s in scopes):
        sys.exit(f"scope: {unit} may not change {path}")
PYCODE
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
