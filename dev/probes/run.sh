#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"

if [ -z "${XSH:-}" ]; then
  if [ -x "$ROOT/.work/tools/xsh" ]; then
    XSH=$ROOT/.work/tools/xsh
  else
    XSH=$ROOT/../../tools/xsh
  fi
fi
if [ -z "${XSHT:-}" ]; then
  if [ -x "$ROOT/.work/tools/xsht" ]; then
    XSHT=$ROOT/.work/tools/xsht
  else
    XSHT=$ROOT/../../tools/xsht
  fi
fi
REV=aefac4c66738423eabc7269fb7cf824be13aa592
SCRATCH=.work/tmp/probes
LOG=$SCRATCH/check.log

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

[ -x "$XSH" ] || fail "missing executable $XSH"
[ -x "$XSHT" ] || fail "missing executable $XSHT"
command -v python3 >/dev/null 2>&1 || fail "python3 is required for the fcntl lock oracle shim"
python3 -c 'import fcntl' >/dev/null 2>&1 || fail "python3 fcntl is required for the fcntl lock oracle shim"

"$XSH" -V | grep -q "$REV" || fail "xsh is not pinned revision $REV"
"$XSHT" -V | grep -q "$REV" || fail "xsht is not pinned revision $REV"
printf 'toolchain: %s\n' "$("$XSH" -V)"
PATH="$PATH:/sbin" sha256sum "$XSH" "$XSHT"

rm -rf "$SCRATCH"
mkdir -p "$SCRATCH"

check_one() {
  file=$1
  st=0
  "$XSHT" check "$file" >"$LOG" 2>&1 || st=$?
  if [ "$st" -ne 0 ]; then
    cat "$LOG" >&2
    fail "xsht check failed for $file (exit $st)"
  fi
  printf 'check ok: %s\n' "$file"
}

run_one() {
  file=$1
  st=0
  "$XSH" "$file" >"$LOG" 2>&1 || st=$?
  if [ "$st" -ne 0 ]; then
    cat "$LOG" >&2
    fail "probe failed for $file (exit $st)"
  fi
  printf 'run ok: %s: %s\n' "$file" "$(tail -n 1 "$LOG")"
}

expect_check_failure() {
  file=$1
  shift
  st=0
  "$XSHT" check "$file" >"$LOG" 2>&1 || st=$?
  if [ "$st" -ne 2 ]; then
    cat "$LOG" >&2
    fail "reproducer $file expected check exit 2, got $st"
  fi
  for pattern in "$@"; do
    if ! grep -qF -- "$pattern" "$LOG"; then
      cat "$LOG" >&2
      fail "reproducer $file did not report: $pattern"
    fi
  done
  printf 'repro recorded: %s (%s)\n' "$file" "$(head -n 1 "$LOG")"
}

for file in \
  dev/probes/bytes_probe.xsh \
  dev/probes/int_probe.xsh \
  dev/probes/io_probe.xsh \
  dev/probes/durability_probe.xsh \
  dev/probes/locks_probe.xsh \
  dev/probes/shm_probe.xsh \
  dev/probes/memory_ds_probe.xsh \
  dev/probes/language_probe.xsh \
  dev/probes/mods/main.xsh \
  dev/probes/cancellation_probe.xsh \
  dev/probes/capability_probe.xsh \
  dev/probes/handle_probe.xsh \
  dev/probes/shm_map_probe.xsh \
  dev/probes/helpers/int_child.xsh \
  dev/probes/helpers/lock_try.xsh \
  dev/probes/helpers/lock_hold.xsh \
  dev/probes/helpers/handle_try.xsh \
  dev/probes/helpers/handle_hold.xsh \
  dev/probes/helpers/cancel_child.xsh \
  dev/probes/helpers/recursion_child.xsh \
  dev/probes/helpers/shm_child.xsh \
  dev/probes/mods/shared/core.xsh \
  dev/probes/mods/sub/helper.xsh
do
  check_one "$file"
done

for probe in \
  dev/probes/bytes_probe.xsh \
  dev/probes/int_probe.xsh \
  dev/probes/io_probe.xsh \
  dev/probes/durability_probe.xsh \
  dev/probes/locks_probe.xsh \
  dev/probes/handle_probe.xsh \
  dev/probes/shm_map_probe.xsh \
  dev/probes/shm_probe.xsh \
  dev/probes/memory_ds_probe.xsh \
  dev/probes/language_probe.xsh \
  dev/probes/mods/main.xsh \
  dev/probes/cancellation_probe.xsh \
  dev/probes/capability_probe.xsh
do
  run_one "$probe"
done

expect_check_failure dev/probes/helpers/restricted_effect.xsh \
  'check.effect-violation' 'requires the `process` effect'

expect_check_failure dev/probes/repro/repro_lock_range.xsh \
  'unknown module API `unix.lock_range`'
expect_check_failure dev/probes/repro/repro_fsync_fd.xsh \
  'unknown module API `unix.fsync_fd`'
expect_check_failure dev/probes/repro/repro_ftruncate_fd.xsh \
  'unknown module API `unix.ftruncate_fd`'
expect_check_failure dev/probes/repro/repro_pread_pwrite.xsh \
  'unknown module API `unix.pread_fd`' 'unknown module API `unix.pwrite_fd`'
expect_check_failure dev/probes/repro/repro_open_fd_create.xsh \
  'unknown named parameter `create`'
expect_check_failure dev/probes/repro/repro_mmap_shm.xsh \
  'unknown module API `unix.mmap_file`'
expect_check_failure dev/probes/repro/repro_mutable_bytes.xsh \
  'unknown method `set_u8` on Bytes'
expect_check_failure dev/probes/repro/repro_recursive_record.xsh \
  'check.recursive-type'

"$XSHT" api module:sqlite >"$LOG" 2>&1 || fail "xsht api module:sqlite failed"
grep -qF 'api: module.sqlite' "$LOG" || fail "sqlite module is not registered in the pinned registry"
printf 'capability evidence: sqlite standard module is registered\n'
for symbol in sqlite3_busy_handler sqlite3_progress_handler sqlite3_extension_init; do
  if ! LC_ALL=C grep -aq "$symbol" "$XSH"; then
    fail "pinned xsh lacks linked sqlite symbol: $symbol"
  fi
done
printf 'capability evidence: pinned xsh binary contains bundled sqlite symbols\n'
"$XSH" --help >"$LOG" 2>&1 || fail "xsh --help failed"
for absent in --deny --no-sqlite --sandbox --disable-modules; do
  if grep -qF -- "$absent" "$LOG"; then
    fail "xsh --help unexpectedly advertises $absent"
  fi
done
printf 'capability evidence: xsh --help has no runtime deny or no-sqlite option\n'
printf 'python oracle: %s\n' "$(python3 --version 2>&1)"
printf 'ALL PROBES PASSED\n'
