#!/bin/sh
# Prepares .work in this checkout. The primary checkout holds the pinned tools, corpus and reference build; other worktrees link to them.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
PRIMARY=$(dirname -- "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")
SHARED=$PRIMARY/.work
CORPUS_COMMIT=c93ac416f05635ff5cc490009add936d9753d01d
CRATE=libsqlite3-sys-0.40.0

fail() { echo "setup: $*" >&2; exit 1; }

digest() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) TARGET=aarch64-apple-darwin ;;
    Linux-aarch64) TARGET=aarch64-linux-musl ;;
    Linux-x86_64) TARGET=x86_64-linux-musl ;;
    *) fail "no pinned tools for $(uname -s) $(uname -m)" ;;
esac

pin() {
    awk -v section="[$1]" -v key="$2" '$0 == section { on = 1; next } /^\[/ { on = 0 } on && $1 == key { gsub(/"/, "", $3); print $3 }' "$ROOT/tools.toml"
}

mkdir -p "$SHARED/tools" "$SHARED/src" "$SHARED/tmp"
LOCK=$SHARED/setup.lock
waited=0
until mkdir "$LOCK" 2>/dev/null; do
    waited=$((waited + 1))
    [ "$waited" -lt 300 ] || fail "another setup holds $LOCK; remove it if none is running"
    sleep 1
done
trap 'rmdir "$LOCK"' EXIT
trap 'exit 1' HUP INT TERM

for tool in xsh xsht; do
    if [ "$tool" = xsh ]; then section=targets.$TARGET; else section=$tool.$TARGET; fi
    want=$(pin "$section" sha256)
    [ -n "$want" ] || fail "tools.toml has no digest for $section"
    if [ ! -f "$SHARED/tools/$tool" ] || [ "$(digest "$SHARED/tools/$tool")" != "$want" ]; then
        curl -fsSL -o "$SHARED/tools/$tool.new" "$(pin "$section" url)"
        [ "$(digest "$SHARED/tools/$tool.new")" = "$want" ] || fail "$tool digest mismatch"
        chmod 755 "$SHARED/tools/$tool.new"
        mv "$SHARED/tools/$tool.new" "$SHARED/tools/$tool"
    fi
done

if [ ! -d "$SHARED/src/sqllogictest" ]; then
    rm -rf "$SHARED/src/sqllogictest.new"
    git clone -q https://github.com/gregrahn/sqllogictest "$SHARED/src/sqllogictest.new"
    git -C "$SHARED/src/sqllogictest.new" checkout -q "$CORPUS_COMMIT"
    mv "$SHARED/src/sqllogictest.new" "$SHARED/src/sqllogictest"
fi
[ "$(git -C "$SHARED/src/sqllogictest" rev-parse HEAD)" = "$CORPUS_COMMIT" ] || fail "sqllogictest is not at the pinned commit"

cached=
for candidate in "$HOME"/.cargo/registry/cache/index.crates.io-*/"$CRATE.crate" "$SHARED/src/$CRATE.crate"; do
    if [ -f "$candidate" ]; then cached=$candidate; fi
done
if [ -z "$cached" ]; then
    curl -fsSL -o "$SHARED/src/$CRATE.crate" "https://static.crates.io/crates/libsqlite3-sys/$CRATE.crate"
fi

if [ "$ROOT" != "$PRIMARY" ]; then
    mkdir -p "$ROOT/.work/tmp"
    for name in tools src oracle; do
        link=$ROOT/.work/$name
        if [ -L "$link" ] || [ ! -e "$link" ]; then ln -sfn "$SHARED/$name" "$link"; fi
    done
fi

if [ ! -x "$SHARED/oracle/adapter" ]; then
    mkdir -p "$SHARED/oracle"
    XSH_BIN="$SHARED/tools/xsh" sh "$ROOT/dev/oracle/build.sh"
fi
echo "setup: ready ($TARGET)"
