#!/bin/sh
# Exercise ticket-scope enforcement without a remote or private-name inventory.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TMP="$ROOT/.work/tmp/scope-test-$$"
mkdir -p "$TMP/bin" "$TMP/repo" "$TMP/common/info"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
printf '%s\n' 'SYNTHETIC_PRIVATE_NAME' > "$TMP/common/info/private-names"
cat > "$TMP/ticket.json" <<'JSON'
{"ref":{"repo":"laputa-systems/xsqlite","id":"XSQL-1"},"scope":["src/allowed","docs/exact.md"]}
JSON
cat > "$TMP/bin/git" <<'MOCK'
#!/bin/sh
case "$1 $2" in
  'rev-parse --show-toplevel') printf '%s\n' "$MOCK_TMP/repo" ;;
  'rev-parse --path-format=absolute') printf '%s\n' "$MOCK_TMP/common" ;;
  'show '*) cat "$MOCK_TMP/ticket.json" ;;
  'diff '*) cat "$MOCK_TMP/paths" ;;
  'log '*) cat "$MOCK_TMP/log" ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$TMP/bin/git"
export MOCK_TMP="$TMP" PATH="$TMP/bin:$PATH" TMPDIR="$ROOT/.work/tmp"
printf '%s\n' 'src/allowed/file.xsh' 'docs/exact.md' > "$TMP/paths"
printf '%s\n' 'synthetic commit' > "$TMP/log"
sh "$ROOT/dev/scope.sh" XSQL-1 base
printf '%s\n' 'src/allowed-other/file.xsh' > "$TMP/paths"
if sh "$ROOT/dev/scope.sh" XSQL-1 base > "$TMP/out" 2>&1; then echo 'scope: prefix collision accepted' >&2; exit 1; fi
printf '%s\n' 'src/allowed/file.xsh' > "$TMP/paths"
printf '%s\n' 'SYNTHETIC_PRIVATE_NAME' > "$TMP/log"
if sh "$ROOT/dev/scope.sh" XSQL-1 base > "$TMP/out" 2>&1; then echo 'scope: private name accepted' >&2; exit 1; fi
printf '%s\n' '{"ref":{"repo":"laputa-systems/xsqlite","id":"XSQL-2"},"scope":["src"]}' > "$TMP/ticket.json"
if sh "$ROOT/dev/scope.sh" XSQL-1 base > "$TMP/out" 2>&1; then echo 'scope: wrong ticket accepted' >&2; exit 1; fi
echo 'scope controls: pass (scope, prefix collision, private name, wrong ticket)'
