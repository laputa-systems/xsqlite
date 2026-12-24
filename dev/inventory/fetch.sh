#!/bin/sh
# Fetches every public consumer in projects.tsv at its pinned commit, then checks the inventory against the sources.
set -eu

cd "$(git rev-parse --show-toplevel)"
ROOT=.work/src/consumers
mkdir -p "$ROOT" .work/tmp
awk -F '\t' 'NR > 1 { print $2, $3 }' dev/inventory/projects.tsv > .work/tmp/consumers.txt
while read -r repository commit; do
    dir=$ROOT/$repository
    if [ ! -d "$dir/.git" ]; then git init -q "$dir"; fi
    if ! git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null; then
        git -C "$dir" fetch -q --depth 1 "https://github.com/$repository" "$commit"
    fi
    git -C "$dir" checkout -q --detach "$commit"
done < .work/tmp/consumers.txt
.work/tools/xsh dev/inventory/verify.xsh "$ROOT" > .work/tmp/inventory.txt
tail -n 1 .work/tmp/inventory.txt
