let dir = p".work/tmp/probes/durability"
dir.mkdir() ?? { |_| () }
let sys = system.uname()?.sysname
let is_darwin = sys == "Darwin"
let f = dir / "d.bin"
f.unlink() ?? { |_| () }
f.write_new(bytes.from_text("durable"))?
let again = f.write_new(bytes.from_text("again"))
assert again is Err(_), "write_new is exclusive"
let again_errno = match again { Ok(_) => 0, Err(e) => e.errno ?? -1 }
assert again_errno == 17, "write_new EEXIST errno 17"
assert f.read_text()? == "durable", "write_new kept first content"

let nf = dir / "new.bin"
nf.unlink() ?? { |_| () }
bytes.resize(nf, 8, create: true, exclusive: true)?
let re = bytes.resize(nf, 8, create: true, exclusive: true)
assert re is Err(_), "resize exclusive rejects existing file"
let re_errno = match re { Ok(_) => 0, Err(e) => e.errno ?? -1 }
assert re_errno == 17, "resize exclusive EEXIST errno 17"
let bad_re = bytes.resize(nf, 8, create: false, exclusive: true)
assert bad_re is Err(_), "exclusive without create rejected"

assert fs.fsync(f, durability: .Full) is Ok(_), "fs.fsync Full on file"
assert fs.fsync(f, durability: .Barrier) is Ok(_), "fs.fsync Barrier on file"
assert fs.fsync(dir) is Ok(_), "fs.fsync Full on directory"
assert fs.sync_path(f) is Ok(_), "fs.sync_path default all on file"
assert fs.sync_path(dir, mode: "all") is Ok(_), "fs.sync_path all on directory"
assert fs.sync() is Ok(_), "fs.sync global"
let data_sync = fs.sync_path(f, mode: "data")
if is_darwin {
  assert data_sync is Err(_), "fdatasync unsupported on macOS"
  let errno = match data_sync { Ok(_) => 0, Err(e) => e.errno ?? -1 }
  assert errno == 45, "macOS data sync error ENOTSUP"
  assert fs.sync_path(f, mode: "filesystem") is Err(_), "syncfs unsupported on macOS"
} else {
  assert data_sync is Ok(_), "fdatasync supported on Linux"
  assert fs.sync_path(f, mode: "filesystem") is Ok(_), "syncfs supported on Linux"
}
assert f.write_atomic(bytes.from_text("atomic-full"), durability: .Full) is Ok(_), "Path.write_atomic Full"
assert f.read_text()? == "atomic-full", "write_atomic content"
assert f.write_atomic(bytes.from_text("atomic-barrier"), durability: .Barrier) is Ok(_), "Path.write_atomic Barrier"
assert f.read_text()? == "atomic-barrier", "write_atomic barrier content"
assert fs.fsync(dir) is Ok(_), "directory fsync after publish"

let ds = dir / "dsync.bin"
ds.unlink() ?? { |_| () }
bytes.resize(ds, 0, create: true)?
let dfd = unix.open_fd(ds, write: true, flags: ["dsync"])?
assert unix.write_all_fd(dfd, bytes.from_text("dsync-data")) is Ok(_), "write_all_fd on dsync descriptor"
unix.close_fd(dfd)?
assert bytes.read_at(ds, 0, 10)?.hex() == "6473796e632d64617461", "dsync write visible"
assert fs.fsync(ds) is Ok(_), "file fsync after dsync write"

let g = dir / "gone.bin"
g.unlink() ?? { |_| () }
g.write(bytes.from_text("x"))?
assert (g.exists() ?? false) == true, "file before unlink"
g.unlink()?
assert (g.exists() ?? true) == false, "unlink removes entry"
let unlink_missing = g.unlink()
assert unlink_missing is Err(_), "unlink missing fails"

let src = dir / "src.bin"
let dst = dir / "dst.bin"
let ex = dir / "ex.bin"
src.unlink() ?? { |_| () }
dst.unlink() ?? { |_| () }
ex.unlink() ?? { |_| () }
src.write(bytes.from_text("one"))?
dst.write(bytes.from_text("two"))?
ex.write(bytes.from_text("ex"))?
let rn = src.rename(to: dst)
assert rn is Err(_), "Path.rename refuses existing destination"
assert (src.exists() ?? false) == true and dst.read_text()? == "two", "refused rename changes nothing"
src.rename(to: dst, overwrite: true)?
assert (src.exists() ?? true) == false and dst.read_text()? == "one", "Path.rename overwrite replaces"
assert fs.rename_noreplace(ex, dst) is Err(_), "rename_noreplace refuses existing destination"
assert ex.read_text()? == "ex", "rename_noreplace kept source"
ex.rename(to: src)?
assert fs.rename_noreplace(src, dir / "fresh.bin") is Ok(_), "rename_noreplace to absent succeeds"
let one = dir / "swap1.bin"
let two = dir / "swap2.bin"
one.unlink() ?? { |_| () }
two.unlink() ?? { |_| () }
one.write(bytes.from_text("A"))?
two.write(bytes.from_text("B"))?
fs.rename_exchange(one, two)?
assert one.read_text()? == "B" and two.read_text()? == "A", "rename_exchange swaps"
assert fs.fsync(dir) is Ok(_), "directory fsync after renames"

print f"durability_probe: fsync/fullfsync, barrier, dir fsync, data/filesystem modes branch ({sys}), exclusive create, unlink, rename"
