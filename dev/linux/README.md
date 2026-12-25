# Linux musl checks

`sh dev/linux/run.sh [amd64|arm64 ...]` runs `make check`, `make interop`, `make
differential`, `make controls` and `make conformance` on Linux musl in an Alpine
container pinned by digest, using the pinned `xsh` and `xsht` for each target
from `tools.toml`. With no arguments it runs the host's architecture; pass
`amd64 arm64` to run both.

The container has no pinned contents beyond the Alpine image; `apk add` installs
`build-base`, `git`, `curl` and `su-exec` from the Alpine repositories, then
`su-exec` drops to the invoking user so files written into the bind mounts stay
that user's; the receipt records the distribution, libc, kernel, compiler and
tool digests. A run whose target architecture differs from the host, or whose
host CPU is a QEMU virtual CPU, is labelled `emulated`.

Each architecture gets a receipt at `.work/tmp/linux-receipts/<arch>.tsv` (or
`$LINUX_RECEIPT_DIR`) and the failed check log stays beside it. When no
container runtime is available the script prints `not run` and exits nonzero.
`LINUX_REVISION` selects the committed tree to test (default `HEAD`).

## Emulation limits

The pinned xsh resolves paths beneath a root with Linux `openat2` and refuses
roots without it. Rosetta on macOS answers `openat2` with `ENOSYS` although the
kernel is 7.3, so an amd64 container emulated by Rosetta fails every test that
removes a temporary root (`fs-root: could not remove temporary root: Function
not implemented (os error 38)`). Run amd64 inside a real x86_64 Linux kernel
(for example a qemu-system-x86_64 virtual machine) instead.
