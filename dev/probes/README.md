# Pinned XSH toolchain probes

Evidence for what the pinned XSH pair (`release-375bafb2724aec366a0239b931fe727b291d627f`) can and cannot
provide as the base for a database engine written purely in XSH. No probe uses or executes XSH's standard
`sqlite` module; SQLite, Python fcntl, and the host OS are reference/oracle tools only.

## Running

```sh
sh dev/probes/run.sh
```

`run.sh` verifies both binaries report the pinned revision, prints their sha256, checks every probe and helper
with `xsht check`, runs every probe with `xsh`, checks each negative reproducer exits 2 with its expected
diagnostic, and records the capability evidence. Scratch files live under `.work/tmp/probes/`. The probes
were executed on macOS arm64 (Darwin 27.3.0, Python 3.15.1) and Linux arm64 musl (Alpine 3.20.10 arm64
container, kernel 7.3.7 aarch64, image `sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc`,
Python 3.12.13); Linux amd64 musl has not been run. `python3` with `fcntl` is required only by `locks_probe.xsh` and
`handle_probe.xsh` as a byte-range fcntl oracle shim (`helpers/fcntl_ops.py`), not by the engine API surface.

## Capability matrix

| Area | Capability | Status | Exact API | Evidence | What the engine needs / note |
|---|---|---|---|---|---|
| Bytes | All 256 byte values, embedded NUL, byte indexing | supported | `bytes.from_ints`, `Bytes.byte_at`, `Bytes.len`, `Bytes.hex` | `bytes_probe.xsh` | Byte-exact records and BLOB storage; `byte_at` is `Int?`, no UTF-8 decoding |
| Bytes | Slicing, concatenation, comparison, search | supported | `Bytes.slice`, `Bytes[..]`, `bytes.concat`, `bytes.zero`, `Bytes.find`, `Bytes.compare` | `bytes_probe.xsh` | Page/cell/record images; every operation produces a new `Bytes` |
| Bytes | u16/u32 BE/LE pack and unpack | supported | `bytes.pack_be`, `bytes.unpack_be`, `bytes.pack_le`, `bytes.unpack_le` | `bytes_probe.xsh` | Page headers, WAL frames/headers, checksum words; only widths 1, 2, 4, 8 |
| Bytes | u24/u48 big-endian encode and decode | workaround | Pack as width 4/8 then `Bytes.slice(1)`/`slice(2)`; decode by zero-padding to 4/8 and `bytes.unpack_be` | `bytes_probe.xsh` | 3-byte cell payload sizes and 6-byte WAL frame sizes; no width-3/6 API, extra copy per field |
| Bytes | Signed i8/i16/i32/i64 including i64 extremes | supported | `bytes.pack_signed`, `bytes.unpack_signed` (width 1/2/4/8, endian big/little); `unpack_be` width 8 is signed | `bytes_probe.xsh` | Signed SQLite integers; i64 minimum literal must be written `-9223372036854775807 - 1` |
| Bytes | Float bit patterns: -0.0, infinities, NaN, binary16/bfloat16/binary32/binary64 | supported | `bytes.pack_float`, `bytes.unpack_float` | `bytes_probe.xsh` | Exact IEEE doubles and signed zero; NaN payloads are canonicalized to positive quiet NaN on encode (source `bytes.rs:338-340,370-373`) |
| Bytes | Text/Bytes conversion, invalid UTF-8, lossy decode | supported | `bytes.from_text`, `Bytes.utf8`, `Bytes.decode_lossy` | `bytes_probe.xsh` | TEXT vs BLOB fidelity; invalid UTF-8 rejected by `utf8`, U+FFFD explicit in `decode_lossy`; NUL preserved |
| Bytes | Mutable byte buffer / in-place page patching | missing | none; `Bytes` is immutable and `concat`/`slice`/`from_ints` copy | `memory_ds_probe.xsh`, `repro/repro_mutable_bytes.xsh` | Patching checksums, cell pointers and headers in a page image requires an O(page) copy per edit or `List[Int]`; see closing API below |
| Integers | Checked add/sub/mul/neg/div/rem, overflow and divide-by-zero | supported | `+ - * / %`, unary `-`; runtime exit 3 `integer-overflow` / `division-by-zero` | `int_probe.xsh`, `helpers/int_child.xsh` | SQLite arithmetic semantics must be implemented on top; these errors are not captured by `try` |
| Integers | 64-bit word shifts, masks and XOR | supported | `Int.word_shl`, `word_shr`, `word_sar`, `word_and`, `word_or`, `word_xor`; non-negative `bit_and`, `bit_or`, `clear_bits` | `int_probe.xsh` | WAL checksum arithmetic, bitfields; shift counts outside 0..63 fail `integer-bitset`; bitset methods reject negative operands |
| Integers | Unsigned 32-bit wrapping arithmetic for WAL checksums | workaround | Keep `Int` in 0..4294967295 and mask with `.word_and(4294967295)`; u32 add fits i64; u32 multiply needs 16-bit split | `int_probe.xsh` | WAL s0/s1 wrapping add/mask works; no u32 type or wrapping operator; `max*max` overflows i64 and needs `mul32` split |
| Integers | Division/remainder signs | supported | `/` truncates toward zero; `%` sign follows dividend; `min % -1` fails `integer-overflow` | `int_probe.xsh` | SQL integer division/remainder behavior |
| Positioned IO | Path-based read, middle write, extend past EOF, truncate | supported | `bytes.read_at`, `bytes.write_at`, `bytes.zero_at`, `bytes.resize`, `Path.truncate` | `io_probe.xsh` | Page read/write/truncate; `write_at` past EOF zero-fills the gap; no implicit sync |
| Positioned IO | Short read at EOF | supported | `FsFile.read_at(offset, count)` returns a short read at EOF and empty past EOF; path-based `bytes.read_at` still fails `failed to fill whole buffer` and needs a `fs.stat` clamp | `handle_probe.xsh`, `io_probe.xsh`; source `bytes.rs:474-502` | Last partial page / EOF probe through the open handle, no stat clamp |
| Positioned IO | One open descriptor across many operations; positioned fd IO | supported | `fs.open_file(path, writable:, create:, exclusive:)` -> `FsFile`; `FsFile.read_at`, `write_at`, `size`, `identity`, `resize`, `sync`, `sync_data`, `close`; positioned `pread`/`pwrite` (source `fs.rs:2997-3155`) | `handle_probe.xsh` | One descriptor for the pager lifetime: no reopen-per-operation, independent of file offset; legacy `unix.*_fd` remains without create/exclusive and with a shared seek offset |
| Positioned IO | Descriptor identity across rename/replacement/unlink | supported | `FsFile.identity()` (dev, ino) vs `fs.stat`, `unix.fd_stat`; the open handle keeps the old inode across `Path.rename(to:, overwrite: true)` and `Path.unlink()` | `handle_probe.xsh`, `io_probe.xsh` | Journal/WAL file identity, atomic replacement checks, unlink-while-open |
| Positioned IO | Truncate an open descriptor | supported | `FsFile.resize(size)` shrinks or extends with zeros on the held inode; a read-only handle resize fails errno 22 | `handle_probe.xsh` | Truncation targets the descriptor's inode, not whatever the path names now; `Path.truncate`/`bytes.resize` remain path-based |
| Durability | File fsync with F_FULLFSYNC / barrier on macOS, fsync on Linux | supported | `fs.fsync(path, durability: .Full/.Barrier)`, `FsRoot.fsync`, `Path.write_atomic(..., durability:)`, `FsRoot.write_atomic` | `durability_probe.xsh`; source `fs.rs:823-853` | Commit/checkpoint boundaries; macOS `.Full` issues `F_FULLFSYNC`, `.Barrier` issues `F_BARRIERFSYNC` (source `fs.rs:835-836`) |
| Durability | Directory fsync | supported | `fs.fsync(dir)`, `fs.sync_path(dir, mode: "all")` | `durability_probe.xsh` | Durability of create/unlink/rename directory entries |
| Durability | fdatasync | workaround | `fs.sync_path(path, mode: "data")` succeeds on Linux (`control.rs:26-27`), returns ENOTSUP errno 45 on macOS (`control.rs:30`) | `durability_probe.xsh` | On macOS use `.Full` fsync (stronger); path-based only, no descriptor variant |
| Durability | fsync/fdatasync on an open descriptor | supported | `FsFile.sync(durability: .Full/.Barrier)`, `FsFile.sync_data()` (macOS `F_BARRIERFSYNC`, Linux `fdatasync`; source `fs.rs:3128-3160`) | `handle_probe.xsh` | Sync the exact inode after rename/unlink or avoid path races; descriptor-held pager commit boundary |
| Durability | Exclusive create | supported | `fs.open_file(path, create: true, exclusive: true)` (EEXIST errno 17; exclusive without create is refused); also `Path.write_new`, `bytes.resize(create: true, exclusive: true)` | `handle_probe.xsh`, `durability_probe.xsh` | Database/journal creation in one `O_CREAT|O_EXCL` open, no create-then-open race |
| Durability | Unlink, rename replace, no-replace, exchange, atomic publish | supported | `Path.unlink`, `Path.rename(to:, overwrite:)`, `fs.rename_noreplace`, `fs.rename_exchange`, `FsRoot.rename(replace:)`, `FsRoot.write_atomic`, `Path.write_atomic` | `durability_probe.xsh`, `io_probe.xsh` | Journal/WAL publication. `Path.rename` defaults to no-replace with a separate check; use `overwrite: true`, `FsRoot.rename(replace: true)` or atomic writers; `Path.write_atomic` fsyncs file but not parent, `FsRoot.write_atomic` fsyncs both |
| Locks | Whole-object exclusive/shared lock | supported | `fs.lock(path, shared, nonblocking, mode)` -> `FsLock`, `fs.unlock`, `fs.lock_identity`; uses `rustix::fs::flock` at `src/modules/fs.rs:2920` | `locks_probe.xsh` | Single-writer coordination, directory locks, symlink refusal, creates missing file, WouldBlock facet; no lock upgrades |
| Locks | Two-process exclusion and SIGKILL release | supported | same; `run`/`spawn` child + `process.kill` | `locks_probe.xsh`, `helpers/lock_try.xsh`, `helpers/lock_hold.xsh` | Crash recovery assumes kernel releases flock on process death; kill -9 is not power-loss proof |
| Locks | Byte-range fcntl/OFD locks (SQLite lock protocol) | supported | `fs.set_range(file, offset, length, .Shared/.Exclusive/.Unlocked)` with `WouldBlock` facet; `fs.range_blocked(file, offset, length, mode)` probe; `F_OFD_SETLK`/`F_OFD_GETLK` on the handle descriptor (source `fs.rs:3180-3270`); length 0 reaches EOF | `handle_probe.xsh`, `helpers/handle_try.xsh`, `helpers/handle_hold.xsh` | SQLite PENDING/RESERVED/SHARED/EXCLUSIVE byte ranges, shared readers, upgrade/downgrade by calling again; the lock belongs to the open file description, so another process or our second handle conflicts and close/process death releases it |
| Locks | Interaction with SQLite fcntl byte-range locks | supported for FsFile ranges, flock still a hazard | an `FsFile` OFD range conflicts with another process's POSIX fcntl records in both directions, and SIGKILL of the holder releases it; whole-object `fs.lock` (flock) on macOS still interacts with fcntl at whole-file granularity (flock exclusive blocks fcntl exclusive at PENDING_BYTE 1073741824, fcntl shared blocks flock exclusive); on Linux arm64 musl flock and fcntl are independent in both directions | `handle_probe.xsh`, `locks_probe.xsh`, `helpers/fcntl_ops.py` | Use `FsFile` + `fs.set_range` for the SQLite lock protocol, never `fs.lock`; macOS flock is a hazard, Linux arm64 musl passed its independent branches in an Alpine 3.20 container |
| Shared memory | mmap / MAP_SHARED shared memory for WAL -shm | missing | none; `xsht api search:mmap` is missing and only the internal allocator calls `mmap` (`crates/xsh-allocator/os/unix.rs:157,215`) | `repro/repro_mmap_shm.xsh` | SQLite -shm needs a mapped shared region plus byte-range locks; see closing API |
| Shared memory | File-backed shared region workaround | workaround | `bytes.resize`/`bytes.read_at`/`bytes.write_at` plus `unix.*_fd` and `fs.lock` whole-object lock | `shm_probe.xsh`, `helpers/shm_child.xsh` | Cross-process visibility on a synthetic file works for an xsqlite-only format, but not SQLite's -shm layout/protocol and without lock-free atomics |
| Memory/DS | Bytes immutable value semantics, copy per edit | supported (semantics) | see mutable-buffer row | `memory_ds_probe.xsh` | Predictable sharing but O(page) copy per field edit; no mutable buffer |
| Memory/DS | List/Map value semantics and mutation cost class | supported (COW) | `List.push` returns new; `xs += [v]`; `xs[i] = v`; `Map[k] = v`; `Map.remove` returns new | `memory_ds_probe.xsh` | Alias is unchanged after mutation (copy-on-write). Unique-list growth was linear (~68 ns/item at 1000, 10000); appending while an alias is live copies and grows quadratically per item (1950 -> 14832 ns/item across 1000 -> 10000); map insertion grew linearly (~487 ns/item). Avoid long-lived list aliases while appending |
| Memory/DS | List/Map operations and key domain | supported | `List.len/get/push/join/extend`, `Map.get/keys/values/len`; map keys are `Str` (value type `Map[V]`) | `memory_ds_probe.xsh` | Integer-keyed maps need encoding or indexed lists |
| Memory/DS | Recursion depth limit | supported (bounded) | at most 100000 open calls; runtime `stack-overflow` exit 3 | `memory_ds_probe.xsh`, `helpers/recursion_child.xsh`; SPEC 4480-4487 | 99999 frames succeeds (100000 open calls), 100000 fails; heap-backed, not native stack; deep expression eval must stay below or iterate |
| Types | Recursive union/enum AST with payloads | supported | recursive `enum Expr { Num(Int), Add(Expr, Expr), ... }`; exhaustive `match`; nominal equality | `language_probe.xsh` | Recommended AST representation; enums are tagged unions with payloads |
| Types | Enums with payloads and Str-backed wire values | supported | `enum`, payload variants, `match`, `.require(Enum)`, JSON encode/decode | `language_probe.xsh` | AST tags, storage classes, error categories |
| Types | Recursive record types | missing | `type Node = {children: List[Node]}` rejected `check.recursive-type` (`src/sema/constants.rs:1838`) | `repro/repro_recursive_record.xsh`, `language_probe.xsh` | Use recursive enums or arena-indexed records; see closing API |
| Types | Dynamic dispatch | supported | callable type `type IntOp = pure(a: Int, b: Int) -> Int`, records with callable fields, runtime-selected callable; first-class `Proc`/`Pure` with `.call` | `language_probe.xsh`; SPEC 3952-3958, 4582-4600 | Plan operators/iterators via enums + callable records; no trait/interface system (`docs/DESIGN.md:215`) |
| Streams | Lazy streams/generators for row iteration | supported | `stream`, `yield`, `yield @source`, `defer` cleanup on early break, pipelines `map/take/collect`, `collect { for ... }` | `language_probe.xsh`; SPEC 3936-3990 | Row iteration, LIMIT/early stop cleanup; a `yield` is rejected inside `within` (SPEC 5100) |
| Modules | Imports across directories | supported with config | `use a.b` resolves importing file dir, `XSH_MODULE_PATH`, nearest `xsht-config.ini module_path` roots; `module.load(path)?.require(Contract)` | `mods/main.xsh`, `mods/xsht-config.ini`, `mods/sub/helper.xsh`, `mods/shared/core.xsh` | Single src tree with project module roots; sibling parent directories are not searched without `module_path`; modules hold declarations only |
| Errors | Error families with payloads, facets, causes, errno | supported | `error F = A(payload) : Facet | B`; `Result`; `e is Facet`; `e.message`; `e.errno: Int?`; `Err(Outer, cause: inner)` | `language_probe.xsh`, `int_probe.xsh`, `io_probe.xsh`; SPEC 1466-1540 | Map SQLite primary/extended errors and host errno onto nominal families; branch on variants/facets, not strings |
| Cancellation | Deadlines, timeouts, process cancel, signal cleanup | supported | `within DURATION { ... }`, `run --timeout`, `process.wait_timeout`, `ProcessHandle.cancel`, `process.kill`; SIGINT/SIGTERM -> Canceled exit 3 with `defer`/`errdefer` | `cancellation_probe.xsh`, `helpers/cancel_child.xsh`; SPEC 5079-5136, 5716-5755 | Query deadlines, busy retry, graceful shutdown; deadlines are checkpoint-based, not preemptive for CPU-bound host calls (SPEC 5105-5116) |
| Capability | Static effect annotations | supported | `proc f(...) [fs]` etc.; undeclared `run`/process/fs/time rejected by checker | `helpers/restricted_effect.xsh` (checked, expected failure) | Organize engine modules by effect; static only, not a runtime sandbox (`docs/DESIGN.md:169`) |
| Capability | Runtime denial of sqlite module or subprocesses | missing | none; `xsh --help` has no deny/sandbox option, `xsh --deny=sqlite` is an unknown option (exit 2), top-level `run` succeeds | `capability_probe.xsh` | Native qualification needs a runtime/module policy or external sandbox; see closing API |
| Capability | Build without sqlite | missing | `sqlite` module and bundled `rusqlite` are unconditional: `Cargo.toml:108`, `src/modules/mod.rs:29`, `crates/xsh-registry/src/signature/modules.rs:195-198`; features `Cargo.toml:72-83` have no sqlite feature; pinned binary contains `sqlite3_busy_handler`/`sqlite3_progress_handler`/`sqlite3_extension_init` | `run.sh` evidence checks and source citations | No independent no-sqlite witness exists at this pin; see closing API |
| Capability | Linux child confinement primitives | missing on macOS | `linux.run_confined` (Landlock, Linux only), `linux.set_no_new_privs` returns ENOSYS errno 78 on macOS | `capability_probe.xsh` | Confining oracle/children on macOS needs an external sandbox; these do not deny the XSH sqlite module |

## Missing primitives and their smallest closing API

Each reproducer below is checked by `run.sh` and must exit 2 with the recorded diagnostic.

Revision `375bafb2724aec366a0239b931fe727b291d627f` closed the open-handle and byte-range lock gaps through the `FsFile` primitive (`fs.open_file`; positioned `read_at`/`write_at`, `size`, `identity`, `resize`, `sync`/`sync_data`, `close`) and OFD range locks (`fs.set_range`, `fs.range_blocked`), proved by `handle_probe.xsh`. The `unix.*` reproducers (`repro_lock_range.xsh`, `repro_fsync_fd.xsh`, `repro_ftruncate_fd.xsh`, `repro_pread_pwrite.xsh`, `repro_open_fd_create.xsh`) stay checked by `run.sh` only to record that those legacy `unix.*` names are not the API; the capability is no longer missing.

| Missing primitive | Minimal reproducer | Observed diagnostic | Smallest general-purpose API that closes it |
|---|---|---|---|
| Mutable byte buffer | `repro/repro_mutable_bytes.xsh`: `let b = bytes.zero(4)?; b.set_u8(0, 1)?` | `check.unknown-method: unknown method \`set_u8\` on Bytes` | `bytes.buffer(length: Int) -> Result[ByteBuffer, Error]` with `set_u8(offset, value)`, `set_be(offset, width, value)`, `put(offset, data)`, `fill(offset, length, byte)`, `freeze() -> Bytes`; `Bytes` stays immutable and `ByteBuffer` is explicitly mutable |
| Recursive record types | `repro/repro_recursive_record.xsh`: `type Node = {value: Int, children: List[Node]}` | `check.recursive-type: recursive or expanding application of \`Node\` is not supported` | Permit recursive nominal records with heap indirection (`Node?`, `List[Node]` or a `Box[T]` wrapper), or keep recursive enums as the AST union; arena-indexed records (`List[Node]` + `Int` ids) are the current workaround |
| mmap / shared memory | `repro/repro_mmap_shm.xsh`: `unix.mmap_file(p"x", 0, 4096, writable: true)` | `check.unknown-module-api: unknown module API \`unix.mmap_file\`` | `unix.mmap_file(fd: Int, offset: UInt, length: Int, writable: Bool, shared: Bool) -> Result[MappedRegion, Error]` with byte `slice`/write, `msync`, and `unmap`; `MappedRegion` tied to a scope so mapping lifetime is explicit |
| Runtime module/process denial and no-sqlite build | Recorded in `run.sh` and `capability_probe.xsh`: `xsh --deny=sqlite SCRIPT` exits 2 `unknown xsh option`; `xsh --help` has no deny/sandbox/no-sqlite flag; `xsht api module:sqlite` matches; binary contains `sqlite3_*` symbols | Not a single XSH name error because the missing surface is CLI/build policy | Add a runtime capability profile (for example `--deny=sqlite,process` enforced by the evaluator on module resolution and `run`/`process` effects, not only the checker) and a Cargo feature/product build that omits the `sqlite` module and bundled `rusqlite` so a no-sqlite independent witness exists |

## Pinned source evidence

Revision `375bafb2724aec366a0239b931fe727b291d627f`:

- `src/modules/fs.rs:2880-2957` — `fs.lock` opens with `O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC` (directories `O_RDONLY|O_DIRECTORY`), selects `FlockOperation`, and calls `rfs::flock` at line 2919; `unlock_file` calls `FlockOperation::Unlock` at line 2956. Whole-object `flock(2)` only.
- `src/modules/fs.rs:2997-3036` — `fs.open_file` opens with rustix `openat` using `O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK` plus optional `O_CREAT`/`O_EXCL`; refuses symlinks, directories and non-regular files; `exclusive` requires `create`.
- `src/modules/fs.rs:3038-3161` — `FsFile` operations: positioned `pread`/`pwrite` loops (`read_at`, `write_at`), `file_size`, `fs_file_identity`, `ftruncate` resize, `sync_file`/`sync_data` (macOS `F_BARRIERFSYNC` at line 3149, Linux `fdatasync` at line 3139), `close_file`.
- `src/modules/fs.rs:3180-3270` — `ofd_fcntl` calls `libc::fcntl` with `F_OFD_SETLK`/`F_OFD_GETLK`; `EAGAIN`/`EACCES` carry the `WouldBlock` facet; `set_range` at line 3232 and `range_blocked` at line 3251; unsupported off Linux/macOS.
- `src/modules/fs.rs:823-853` — durability sync; macOS `F_BARRIERFSYNC`/`F_FULLFSYNC` (lines 835-836), Linux `rfs::fsync` (line 852).
- `src/modules/fs/control.rs:10-34` — `fs.sync_path`; Linux-only `fdatasync` (line 27) and `syncfs` (line 29), `NOTSUP` on other hosts (line 30).
- `src/modules/bytes.rs:474-502` — `bytes.read_at` opens by path, seeks, and uses `read_exact` (line 499), so short reads fail.
- `src/modules/bytes.rs:523-541`, `569-595`, `648-652` — `write_at`, `resize`, and width validation (`1|2|4|8` only).
- `src/modules/bytes.rs:338-340`, `370-373` — float NaN canonicalization on pack.
- `src/sema/constants.rs:1838` — recursive type rejection message; `src/diagnostic/code.rs:443` — `check.recursive-type`.
- `Cargo.toml:109` — `rusqlite = { version = "=0.43.0", default-features = false, features = ["bundled", "hooks"] }` (non-optional); `Cargo.toml:72-83` — features with no sqlite switch.
- `src/modules/mod.rs:29` — unconditional `pub(crate) mod sqlite;`; `crates/xsh-registry/src/signature/modules.rs:195-198` — unconditional sqlite module registration.
- `crates/xsh-allocator/os/unix.rs:157,215` — only `mmap`/`munmap` calls in the pinned source; no public mapping API.
- `docs/DESIGN.md:169` — “Effects describe host interaction; they are not an OS sandbox or a grant of access to particular paths.”
- `docs/SPEC.md:4480-4487` — 100000 open-call limit; `docs/SPEC.md:5079-5136` — `within` deadlines/checkpoint rules; `docs/SPEC.md:5716-5755` — cancellation, exit 3, cleanup.

## Other observed toolchain limitations

- `within 40ms { var i = 0; while true { i += 1 } }` is rejected by `xsht check` with
  `compact.indexed-build: indexed IR could not encode full_ir_verification` instead of checking; the
  probe uses `for i in range(1000000000)` inside `within`, which checks and times out correctly.
- `-9223372036854775808` is rejected at check time (`check.int-literal`); use `-9223372036854775807 - 1`
  or parse decimal text.
- `fs.lock` on macOS was observed to interact with fcntl byte-range locks at whole-file granularity. On
  Linux arm64 musl (Alpine 3.20 arm64 container) `locks_probe.xsh` passed the independent flock/fcntl
  branches in both directions. On Linux a second `flock` in the same process conflicts with a shared
  `flock` held on another open file description, so the probe releases the shared lock before trying an
  exclusive one. Linux amd64 musl is unqualified per the qualification contract.
- `bytes.read_at` doesn't return short reads; `unix.read_fd` does. `unix.open_fd` cannot create files.
- No XSH source comments were added; file contents are assertions and documented public contracts.
