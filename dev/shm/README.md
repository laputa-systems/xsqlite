# Positioned pwrite/pread against SQLite's mapped -shm

Evidence for one question: can a process that only does positioned `pread`/`pwrite` on SQLite's
`-shm` file interoperate with SQLite processes that map that file with `mmap(MAP_SHARED)`?
Test tools only, never engine code.

## Pinned inputs and host

| Item | Value |
|---|---|
| SQLite | 3.54.1, source id `2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76` |
| Amalgamation | `.work/src/libsqlite3-sys-0.40.0/sqlite3/sqlite3.c` sha256 `0c657666d819f261cc4007526ad57e1669de9949df7a8ea847aa284a2bf0ee52`; `sqlite3.h` sha256 `d6c84557261893439b341d2e6c35187ae3ea24fbfd843ad94616f72d89242b8c` |
| Reference build flags | The exact flags in `dev/oracle/build.sh` (`-O2 -w` plus the recorded `SQLITE_*` defines) |
| XSH / XSHT | `0.0.1`, revision `be6de06694f173768f54a60d178e327a070ff3aa`, from `.work/tools` |
| Host run | macOS arm64, Darwin 27.3.0, pagesize 16384, Apple clang 21.0.0 |
| Not run | Linux amd64 musl and Linux arm64 musl (no host available); `run.sh` has no macOS-only branch |

`run.sh` verifies the pinned digests, versions and source id, builds the helper against the pinned
amalgamation into `.work/tmp/shm/bin` (the cold `sqlite3.o` compile is about 15 s; checks themselves
are bounded well under 60 s), checks every XSH file with `xsht check`, runs each check, and prints the
per-host table. Scratch databases live only under `.work/tmp/shm/run`.

## Files and where the locks live

- `helper.c`: C test helper linked with the pinned amalgamation. Subcommands: SQLite writer/reader/
  checkpoint/integrity/reader-hold/writer-once test processes, a fork-based SIGBUS probe, a mapped
  grow probe, and the byte-range lock holder. It is a test tool, not engine code.
- `wal_lib.xsh`: pure XSH parsing/encoding for the 48-byte `WalIndexHdr`, the 32-byte WAL header,
  frame headers, the native WAL checksum, and header/WAL agreement.
- `check1_reader.xsh` … `check5_growth.xsh`: the positioned side uses `bytes.read_at` and
  `bytes.write_at` from the pinned `xsh`; the concurrency partners are real SQLite processes or, for
  check 5, a mapped child/helper.
- `control.xsh`: injected violations that the detectors must reject.
- `run.sh`: POSIX sh entrypoint. `sh dev/shm/run.sh` exits 0 when the harness ran and the control
  detected its injected violation; a check row may honestly read `fails`.

XSH has no byte-range lock API at this pin, so every `fcntl` byte-range lock is taken in `helper.c`
and the helper process stays alive holding one descriptor while XSH does positioned I/O and SQLite
processes run. This is recorded, not hidden. The helper applies `F_SETLK` (`F_RDLCK`/`F_WRLCK`) on
the `-shm` byte offsets SQLite uses: `UNIX_SHM_BASE` is 120, write lock byte 120, checkpoint byte
121, recover byte 122, read-lock bytes 123..127 (`WAL_READ_LOCK(i)` is `123+i`), and the dead-man
switch byte 128 (`sqlite3.c:45256-45257`, `sqlite3.c:67166-67171`). This build uses `F_SETLK`
(`sqlite3.c:42389`); no `F_OFD_SETLK` appears in the pinned source. On macOS `fcntl(2)` documents
that traditional record locks are per-process and that closing any descriptor for the file in that
process drops all of them (`man 2 fcntl`), which is why the helper keeps one descriptor open.

## 1. Mapped writer, positioned reader

`check1_reader.xsh` spawns a real SQLite writer (`PRAGMA journal_mode=WAL`, `synchronous=NORMAL`,
`wal_autocheckpoint=0`, page_size=512) that commits one insert at a time until stopped (100 µs
inter-commit pause), and concurrently loops for 1.2 s reading copy 0 at offset 0 and copy 1 at offset
48 with two `bytes.read_at` calls, in the same order as `walIndexTryHdr` (`sqlite3.c:69568-69582`).
It classifies: copies differ (torn), `isInit==0` (malformed), checksum mismatch (`sqlite3.c:69579-69582`),
wrong `iVersion`, accepted headers that go backwards in the same salt generation (`mxFrame` or
`iChange` decreases), and accepted headers whose fields disagree with the WAL header and the commit
frame at `mxFrame` (salts, page size, file coverage, `nTruncate==nPage`, stored frame checksum equals
`aFrameCksum`).

One recorded run on macOS arm64 (counts vary with scheduling): `torn=1306 checksum_rejected=0
malformed=0 version_rejected=0 accepted=6447 backwards=0 disagree=0 distinct_mx_span=25..11378
max_ic=8260 iterations=7753 writer=commits=8261`, status `holds`. Torn reads occurred and were
rejected by the copy comparison; no accepted header went backwards or disagreed with the WAL. This
is an observation, not an ordering proof (section 4).

## 2. Positioned writer, mapped reader

`check2_writer.xsh` prepares a WAL with 8 row commits using real SQLite (leaving WAL and shm
through `_exit`, like a crashed writer), removes the `-shm`, creates a new 32 KiB `-shm`, and spawns
a C lock holder that takes shared DMS byte 128 and exclusive WAL write lock byte 120 the way SQLite
does (`sqlite3.c:45504-45568`, `sqlite3.c:70679-70686`). The XSH script then builds the wal-index
**by pwrite**: `aPgno[]` entries at `136+(frame-1)*4`, hash slots at `16384+slot*2` using SQLite's
`(pgno*383)&8191` linear probe (`sqlite3.c:67519-67533`, `sqlite3.c:68247-68248`, `sqlite3.c:68064-68098`),
`nBackfill`/`aReadMark[]` at offset 96, `nBackfillAttempted` at 128, and both 48-byte header copies
copy 1 then copy 0 (`sqlite3.c:67846-67858`). For each later SQLite commit it appends the new
`aPgno`/hash slots, takes an exclusive WAL read-lock byte 124 (with DMS shared) in a second helper
to update `aReadMark[1]` and the header, releases it, and pauses 25 ms. A real SQLite reader
(`check2` `reader` subcommand) queries `count(*)`, `max(id)`, `sum(id)` in autocommit loops and
requires each result to be a complete committed prefix (0..8); after releasing the write lock a real
SQLite connection runs `PRAGMA integrity_check`.

One recorded run (query counts vary with scheduling): `steps=8 header_count=9 readlock_failures=0
reader_ok=true reader=[queries=112 distinct=9 errors=0 invalid=0 min_count=0 max_count=8 ok=1
first_error=none] integrity_exit=0 integrity=[rows=1 ok=1]`, status `holds`. Readers saw all 9 complete prefix states
and never a partial or corrupt state; `integrity_check` returned `ok`.

## 3. Read marks and real checkpoints

Forward: a prepared WAL has commits at frames 2,3,4 and `mxFrame=8`; a helper holds **shared** lock
on read-lock byte 124 and DMS byte 128, and XSH writes `aReadMark[1]=4` (the third commit frame) by
`bytes.write_at` at offset 104. A real `PRAGMA wal_checkpoint(PASSIVE)` returns
`busy 0 log 8 checkpointed 4` and shm `nBackfill=4`: the mark stops the checkpoint at 4. Baseline on
a fresh WAL with no limiting mark checkpoints `8` and `nBackfill=8`, showing the checkpoint would
pass 4 without the mark. `walCheckpoint` only treats a mark as limiting when it cannot take the
corresponding exclusive read-lock (`sqlite3.c:69187-69205`).

Reverse: a real SQLite `reader_hold` opens a read transaction at frame 4 (`count=2`) and holds its
read lock; a real SQLite `writer_once` commits 3 more rows to `mxFrame=5`; XSH reads the header and
the five `aReadMark` entries with `bytes.read_at`, probes each read-lock byte 124..127 with
`F_SETLK` in the lock helper, finds slot 1 busy with mark 4, and computes its positioned checkpoint
safe frame as 4 (< header `mxFrame=5`). Observed: `busy_slots=1 marks=[1:4] positioned_safe_frame=4
reader_mx=4 later_mx=5`, status `holds`.

## 4. Ordering: source barriers and documented versus observed

### What SQLite relies on (pinned `sqlite3.c`)

- The -shm header is two 48-byte copies at offsets 0 and 48, followed by `WalCkptInfo` at 96
  (nBackfill at 96, five read marks at 100, lock bytes 120..127, `nBackfillAttempted` at 128);
  header total 136 bytes, wal-index page 32768 bytes (`sqlite3.c:67193-67205`, `67266-67273`,
  `67276-67338`, `67345-67351`, `67519-67533`).
- `walIndexWriteHdr` writes copy 1 at 48, calls `walShmBarrier`, then writes copy 0 at 0
  (`sqlite3.c:67846-67858`). Both are `memcpy`, not a single atomic store.
- `walIndexTryHdr` reads copy 0, calls `walShmBarrier`, reads copy 1, rejects if `memcmp` differs,
  requires `isInit`, and verifies the checksum over the first 40 bytes (`sqlite3.c:69544-69594`,
  barrier at 69570, compare at 69573).
- `walShmBarrier` calls `xShmBarrier` (`sqlite3.c:67822-67826`); `unixShmBarrier` executes
  `sqlite3MemoryBarrier()` plus an internal mutex enter/leave (`sqlite3.c:46138-46148`);
  `sqlite3MemoryBarrier` in this pthread build is `__sync_synchronize()` (`sqlite3.c:31072-31078`).
- The reader deliberately assumes atomic aligned 32-bit loads/stores for `aReadMark[]` and
  `nBackfill` (`sqlite3.c:67263-67264`, atomic operations at `70088`, `70137`, `70150`, `70213-70216`).
  After locking a read slot it reads `nBackfill`, barriers, and rechecks the mark and header
  (`sqlite3.c:70199-70220`).
- Writer order: WAL frames are written and (depending on synchronous) synced to the WAL file first;
  only then does `walFrames` append hash entries and call `walIndexWriteHdr` for a commit
  (`sqlite3.c:71153-71172`, `71187-71219`; `walIndexAppend` stores `aPgno` then the hash slot at
  `68247-68248`). Concurrent hash lookups tolerate later entries by checking `iFrame<=iLast` and
  `aPgno[...]==pgno` (`sqlite3.c:70479-70580`).
- Checkpoint limits backfill to the minimum usable read mark and holds the checkpoint lock; the
  lock bytes are 120..127 and DMS at 128 (`sqlite3.c:69187-69205`, `45256-45257`, `45969-46000`).

### What POSIX, Linux and macOS document

- **POSIX.1**: `pread`/`pwrite` are positioned equivalents of `read`/`write`; `mmap` with
  `MAP_SHARED` makes write references change the underlying object and visible to other mappings;
  `msync(MS_SYNC)` synchronizes mapped data to storage; changing the mapped object's size is
  unspecified for added/removed mapped pages. POSIX does **not** specify a cross-process memory
  model, ordering, or atomicity for a `pwrite` racing with a `MAP_SHARED` load/store; in particular
  it documents no 48-byte atomicity and no ordering between two separate `pwrite` syscalls as
  observed by another process's mapping load.
- **Linux man-pages** (published text; no Linux host was available to read the pages locally):
  `mmap(2)` documents `MAP_SHARED` updates as visible to other processes mapping the region and
  carried to the file (with `msync(2)` to control write-back), says the effect of file-size changes
  is unspecified, and documents `SIGBUS` when accessing a page beyond the end of the file, e.g.
  after truncation. `write(2)`/`pread(2)` carry the POSIX statement that a read proved to occur
  after a completed write returns the new data. Linux man-pages also do not document cross-process
  ordering or atomicity between `pwrite` and concurrent mapped loads/stores at arbitrary sizes.
- **macOS 27.3 man pages read on this host**: `mmap(2)` documents `MAP_SHARED` as "Modifications are
  shared" and that "any extension beyond the end of the mapped object will be zero-filled"; it has no
  text on pwrite/mmap coherence, ordering, 48-byte atomicity, or truncation-induced `SIGBUS`.
  `read(2)`/`write(2)` document full reads for a normal file with enough bytes and that `pwrite`
  writes at an offset, without concurrent atomicity or memory ordering; `msync(2)` only flushes
  pages and updates mtime; `fcntl(2)` documents per-process record locks released by any close.
  `munmap(2)`/`fsync(2)` add no coherence or ordering guarantee for pwrite versus a mapping.

### Documented versus observed here

| Property | Status | Evidence |
|---|---|---|
| POSIX/Linux/macOS document pwrite versus MAP_SHARED ordering or 48-byte atomicity | not documented | check 4/README; no host manual states it |
| SQLite relies on its own memory barriers and double-copy protocol | documented in source | `sqlite3.c:67846-67858`, `69544-69594`, `46138-46148`, `31072-31078` |
| pwrite changes are visible to SQLite's mapping (and mapping changes to pread) without msync | observed only | checks 2 and 3; check 1 accepted headers tracked WAL commits |
| Torn header copies are observable and rejected by SQLite's read protocol | observed only | check 1: 2142 torn reads, 0 accepted backwards/agreement failures |
| 32-bit mark/lock bytes behave as individually atomic across pwrite/mmap | observed under exclusive read-lock discipline, not documented | check 2/3; check 2/3 serialized mark updates with byte-124 locks |
| Truncation below a mapped page yields SIGBUS | documented on POSIX/Linux; observed on macOS | `man 2 mmap` (Linux); check 5 signal 10 (`SIGBUS`) |
| pwrite/system-call ordering is a substitute for `walShmBarrier` | not documented and not claimed | two `bytes.write_at` calls are separate syscalls in one process; portable ordering for another process's mapping is absent from POSIX/Linux/macOS documentation |

No ordering guarantee is inferred from check 1 or check 2 merely not failing. The required
cross-process ordering and atomicity are not documented by POSIX, Linux or macOS, and SQLite's
barrier is a process-local compiler/CPU barrier inside SQLite's own mapping code, not a fence for an
external positioned writer.

## 5. File growth, truncation, and SIGBUS

The wal-index is a sequence of 32 KiB regions (`sqlite3.c:67519-67533`, `45451-45457`). SQLite
extends `-shm` before mapping a new region: it fstats the file, writes one byte at the last byte of
each new 4096-byte page, and then `mmap`s the new regions with `MAP_SHARED`
(`sqlite3.c:45796-45882`, page-end writes at 45834-45841, mapping at 45859-45863). Its own comment
records that this reduces SIGBUS chances (`sqlite3.c:45820-45826`); the first connection also
truncates `-shm` to 3 bytes under an exclusive DMS byte-128 lock before downgrading to shared DMS
(`sqlite3.c:45526-45568`).

`check5_growth.xsh` maps region 0 (offsets 0..32767) in a helper process, then grows the file to
65536 bytes from XSH by writing the last byte of each new 4096-byte page with `bytes.write_at`
(mimicking SQLite's extension writes, marker `0x5a` at offset 65535). The helper then maps region 1
at offset 32768 and reads the marker while region 0 remains intact: observed `size=65536
region0_0=17 region0_last=34 region1_last=90 ok=1`, status `holds`. Two child probes confirm the
hazard: truncating the file to 3 bytes while mapped and then touching offset 32768 produced
`signalled=1 signal=10 sigbus=1`; mapping 65536 bytes when the file was 32768 bytes and touching
offset 65535 before growth also produced `signal=10 sigbus=1`. A mapped process can therefore take
SIGBUS if the `-shm` is truncated below its mapping or if it maps/touches pages past current EOF.
Positioned access does not remove that hazard; any writer must respect the DMS lock and grow before
mapping, and a mapped peer must not map beyond the current file size.

## Control: injected violations

`control.xsh` proves the detectors can fail. It injects a torn copy pair (different header bytes),
a checksum-invalid header (changed prefix with old checksum), a same-salt backwards header
(`mxFrame-1`), a checksum-valid header whose `nPage` disagrees with the commit frame in the WAL
(`wal_agreement` returns `npage_mismatch`), and—most importantly—writes `aReadMark[1]=4` by pwrite
while holding only the DMS shared lock, not the shared read-lock byte 124. Without that lock the
real SQLite checkpoint ignores the mark and checkpoints `8` (> 4); check 3's criterion
`checkpointed <= mark_k` therefore detects the violation. Observed: `torn_detected=true
checksum_detected=true backwards_detected=true disagree_detected=true disagree_reason=npage_mismatch
unlocked_mark_k=4 unlocked_checkpointed=8 mark_violation_detected=true`, status `holds`.

## Verdict per host

| Host | Checks 1,2,3,5 | Check 4 ordering | Control | Verdict |
|---|---|---|---|---|
| macOS arm64 (Darwin 27.3.0) | holds in this bounded run | fails: ordering/atomicity not documented, observed only | holds | **not proven** |
| Linux amd64 musl | not run | not run | not run | **not proven** |
| Linux arm64 musl | not run | not run | not run | **not proven** |

On macOS arm64, positioned reads/writes interoperated with real SQLite mappings in the bounded
tests (checks 1, 2, 3, 5 hold; 0 accepted backwards/disagreeing headers; all 9 complete reader
states; checkpoint stopped at pwrite mark 4 both ways; growth worked; SIGBUS observed). That is not
a proof of the contract: check 4 fails because POSIX, Linux and macOS do not document the
cross-process ordering or 48-byte atomicity SQLite's protocol depends on, and Linux hosts were not
run. Positioned access is therefore **not enough** to claim SQLite -shm interoperability as a
documented guarantee, and it also cannot take the byte-range locks itself at this XSH pin (our locks
are in the C helper).

The smallest generic XSH primitive that closes the gap is a scoped shared file mapping:
`unix.mmap_file(fd: Int, offset: UInt, length: Int, writable: Bool, shared: Bool) ->
Result[MappedRegion, Error]` with byte slice/write, `msync`, `munmap`, and an explicit memory
barrier/fence operation so XSH can implement SQLite's reverse-order double-copy header protocol and
32-bit mark accesses. XSH also still needs the byte-range lock primitive
(`unix.lock_range(fd, offset, length, mode, wait)` using `F_OFD_SETLK`/`F_SETLK` on the held
descriptor) identified in `dev/probes/README.md`; positioned access alone provides neither. On
Linux the same checks must be executed before any host verdict can become qualified.
