# Linux musl checks

`sh dev/linux/run.sh [amd64|arm64 ...]` runs `make check`, `make interop`, `make
differential`, `make controls` and `make conformance` on Linux musl in an Alpine
container pinned by digest, using the pinned `xsh` and `xsht` for each target
from `tools.toml`. With no arguments it runs both amd64 and arm64.

The container has no pinned contents beyond the Alpine image; `apk add` installs
`build-base`, `git` and `curl` from the Alpine 3.20 repositories, and the
receipt records the distribution, libc, kernel, compiler and tool digests. A run
on a host whose architecture differs from the target is labelled `emulated`
(true for amd64 on an arm64 host).

Each architecture gets a receipt at `.work/tmp/linux-receipts/<arch>.tsv` (or
`$LINUX_RECEIPT_DIR`) and the failed check log stays beside it. When no
container runtime is available the script prints `not run` and exits nonzero.
`LINUX_REVISION` selects the committed tree to test (default `HEAD`).
