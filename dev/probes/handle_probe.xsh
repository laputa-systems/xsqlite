##! Evidence for the FsFile open-file handle and its byte-range locks: one descriptor for positioned reads and writes, size, identity, resize, sync and close; OFD range locks that conflict with another process's POSIX fcntl records.

let dir = p".work/tmp/probes/handle"
dir.mkdir() ?? { |_| () }
let sys = system.uname()?.sysname
let is_darwin = sys == "Darwin"
let would_block_errno = if is_darwin { 35 } else { 11 }
let exe = applet.current_exe()?
let helpers = process.script_path()?.parent() / "helpers"
let hold_child = helpers / "handle_hold.xsh"
let try_child = helpers / "handle_try.xsh"
let fcntl_py = helpers / "fcntl_ops.py"

let data = dir / "handle.bin"
data.unlink() ?? { |_| () }
let missing = fs.open_file(data)
assert missing is Err(_), "open_file refuses a missing path without create"
let created = fs.open_file(data, create: true)?
created.close()?
assert fs.stat(data)?.size == 0, "open_file create leaves an empty file"
let again = fs.open_file(data, create: true, exclusive: true)
assert again is Err(_), "open_file exclusive refuses an existing file"
let again_errno = match again { Ok(_) => 0, Err(e) => e.errno ?? -1 }
assert again_errno == 17, "open_file exclusive errno 17"
let bad_excl = fs.open_file(dir, exclusive: true)
assert bad_excl is Err(_), "open_file exclusive without create is refused"
assert fs.open_file(dir) is Err(_), "open_file refuses a directory"

let h = fs.open_file(data)?
h.write_at(0, "hello world")?
assert h.size()? == 11, "write_at string extends size to 11"
assert h.read_at(0, 5)? == b"hello", "read_at returns the first five bytes"
assert h.read_at(6, 5)? == b"world", "read_at at an offset"
assert h.read_at(6, 50)? == b"world", "read_at returns a short read at EOF"
assert h.read_at(20, 5)? == b"", "read_at past EOF is empty"
h.write_at(6, bytes.from_text("X"))?
assert h.read_at(0, 11)? == b"hello Xorld", "write_at bytes overwrites in place"
h.write_at(13, "!")?
assert h.size()? == 14, "write_at past EOF extends"
assert h.read_at(11, 3)?.hex() == "000021", "write_at past EOF zero-fills the gap"
let id = h.identity()?
let st = fs.stat(data)?
assert id.dev == st.dev and id.ino == st.ino, "identity matches fs.stat"
assert h.read_at(0, 11)? == b"hello Xorld", "a second read_at keeps the descriptor position independent"

let moved = dir / "moved.bin"
moved.unlink() ?? { |_| () }
data.rename(to: moved, overwrite: true)?
let moved_id = h.identity()?
assert moved_id.ino == id.ino, "renaming the path keeps the open inode"
assert (data.exists() ?? true) == false, "the old path is gone"
h.write_at(0, "H")?
assert moved.read_bytes()?.hex() == "48656c6c6f20586f726c64000021", "write_at reaches the renamed file"
moved.unlink()?
assert h.size()? == 14, "unlinking the path keeps the open handle"
assert h.read_at(0, 5)? == b"Hello", "read_at still works after unlink"
h.resize(4)?
assert h.size()? == 4, "resize shrinks the open file"
assert h.read_at(0, 10)? == b"Hell", "the shrunk file keeps its prefix"
h.resize(6)?
assert h.read_at(0, 10)?.hex() == "48656c6c0000", "resize extends with zeros"
h.sync(durability: .Full)?
h.sync(durability: .Barrier)?
h.sync_data()?
h.close()?

let ro_path = dir / "ro.bin"
ro_path.unlink() ?? { |_| () }
let rw = fs.open_file(ro_path, create: true)?
rw.write_at(0, "keep")?
rw.close()?
let ro = fs.open_file(ro_path, writable: false)?
assert ro.read_at(0, 10)? == b"keep", "a read-only handle reads"
let ro_denied = ro.write_at(0, "no")
assert ro_denied is Err(_), "a read-only handle refuses writes"
let ro_errno = match ro_denied { Ok(_) => 0, Err(e) => e.errno ?? -1 }
assert ro_errno == 9, "read-only write errno 9"
let ro_resize = ro.resize(1)
assert ro_resize is Err(_), "a read-only handle refuses resize"
let ro_resize_errno = match ro_resize { Ok(_) => 0, Err(e) => e.errno ?? -1 }
assert ro_resize_errno == 22, "read-only resize errno 22"
ro.close()?

let scoped_path = dir / "scoped.bin"
scoped_path.unlink() ?? { |_| () }
let other = fs.open_file(scoped_path, create: true)?
with held = fs.open_file(scoped_path)? {
  held.write_at(0, "scoped")?
  fs.set_range(held, 0, 0, .Exclusive)?
  assert fs.range_blocked(other, 0, 1, .Shared)?, "a scoped handle holds an exclusive range"
}
assert !fs.range_blocked(other, 0, 1, .Shared)?, "leaving the scope released the range"
fs.set_range(other, 0, 0, .Exclusive)?
fs.set_range(other, 0, 0, .Unlocked)?
other.close()?

let path = dir / "ranges.bin"
path.unlink() ?? { |_| () }
path.write("0123456789abcdefghijklmnopqrstuvwxyz")?
let a = fs.open_file(path)?
let b = fs.open_file(path)?
fs.set_range(a, 0, 10, .Shared)?
fs.set_range(b, 0, 10, .Shared)?
assert fs.range_blocked(b, 0, 10, .Shared)? == false, "two shared ranges coexist"
assert fs.range_blocked(b, 0, 10, .Exclusive)?, "an exclusive probe sees a shared range"
assert fs.range_blocked(b, 0, 10, .Unlocked)? == false, "an unlocked probe never blocks"
let blocked = fs.set_range(b, 0, 10, .Exclusive)
assert blocked is Err(_), "an exclusive range conflicts with a shared one"
if let Err(e) = blocked {
  assert e is WouldBlock, "range conflict carries WouldBlock"
  assert (e.errno ?? -1) == would_block_errno, f"range conflict errno {would_block_errno}"
}
fs.set_range(a, 20, 10, .Exclusive)?
assert fs.range_blocked(b, 20, 10, .Shared)?, "a probe inside the exclusive range is blocked"
assert fs.range_blocked(b, 30, 10, .Shared)? == false, "a probe starting at the range end is free"
fs.set_range(b, 0, 10, .Unlocked)?
fs.set_range(a, 0, 30, .Exclusive)?
assert fs.range_blocked(b, 5, 1, .Shared)?, "a probe inside an extended exclusive range is blocked"
fs.set_range(a, 0, 30, .Shared)?
assert fs.range_blocked(b, 5, 1, .Shared)? == false, "downgrading to shared frees shared probes"
fs.set_range(a, 25, 0, .Exclusive)?
assert fs.range_blocked(b, 100, 1, .Shared)?, "length zero reaches the end of the file"
fs.set_range(a, 0, 0, .Unlocked)?
assert fs.range_blocked(b, 25, 1, .Shared)? == false, "clearing the range releases it"
a.close()?
b.close()?
let c = fs.open_file(path)?
fs.set_range(c, 0, 0, .Exclusive)?
c.close()?
let d = fs.open_file(path)?
fs.set_range(d, 0, 0, .Exclusive)?
d.close()?

let child_file = dir / "child.bin"
child_file.unlink() ?? { |_| () }
let _ = bytes.write_at(child_file, 0, bytes.from_text("0123456789"), create: true)?
let holder = fs.open_file(child_file)?
fs.set_range(holder, 0, 0, .Exclusive)?
let child_try = run.capture --text $exe $try_child $child_file
assert (child_try.status.exit_code() ?? -99) == 1, "another process cannot take our OFD range"
fs.set_range(holder, 0, 0, .Unlocked)?
let child_ok = run.capture --text $exe $try_child $child_file
assert (child_ok.status.exit_code() ?? -99) == 0, "another process takes the range after we release it"
holder.close()?

let ready = dir / "hold.ready"
ready.unlink() ?? { |_| () }
let hchild = spawn run $exe $hold_child $child_file $ready ?
var seen = false
for i in range(300) {
  if ready.exists() ?? false {
    seen = true
    break
  }
  time.sleep(20ms)?
}
assert seen, "OFD range holder child ready"
let mine = fs.open_file(child_file)?
assert fs.range_blocked(mine, 0, 1, .Shared)?, "another process's OFD range blocks our probe"
let under_child = fs.set_range(mine, 0, 1, .Exclusive)
assert under_child is Err(is WouldBlock), "another process's OFD range blocks our exclusive lock"
process.kill(hchild.pid, signal: "KILL")?
let killed = wait hchild?
assert !killed.ok, "killed OFD range holder did not exit cleanly"
var released = false
for i in range(300) {
  if !(fs.range_blocked(mine, 0, 1, .Shared)?) {
    released = true
    break
  }
  time.sleep(20ms)?
}
assert released, "SIGKILL released the OFD range"
fs.set_range(mine, 0, 1, .Exclusive)?
fs.set_range(mine, 0, 1, .Unlocked)?

let fc = dir / "fcntl.bin"
fc.unlink() ?? { |_| () }
let _ = bytes.write_at(fc, 0, bytes.from_text("0123456789"), create: true)?
let py_ready = dir / "py.ready"
py_ready.unlink() ?? { |_| () }
let ph = spawn run python3 $fcntl_py hold $fc ex 0 0 $py_ready ?
var py_seen = false
for i in range(300) {
  if py_ready.exists() ?? false {
    py_seen = true
    break
  }
  time.sleep(20ms)?
}
assert py_seen, "python POSIX fcntl holder ready"
let ofd = fs.open_file(fc)?
assert fs.range_blocked(ofd, 0, 1, .Shared)?, "a POSIX fcntl write record locks out our OFD probe"
let under_fcntl = fs.set_range(ofd, 0, 1, .Exclusive)
assert under_fcntl is Err(is WouldBlock), "a POSIX fcntl write record blocks our OFD exclusive range"
process.kill(ph.pid, signal: "KILL")?
let py_killed = wait ph?
assert !py_killed.ok, "python fcntl holder killed"
var fcntl_released = false
for i in range(300) {
  if !(fs.range_blocked(ofd, 0, 1, .Shared)?) {
    fcntl_released = true
    break
  }
  time.sleep(20ms)?
}
assert fcntl_released, "killing the POSIX fcntl holder released the range"
fs.set_range(ofd, 0, 10, .Exclusive)?
let py_under_ofd = run.capture --text python3 $fcntl_py try $fc sh 0 10
assert (py_under_ofd.status.exit_code() ?? -99) == 1, "a POSIX fcntl reader is blocked by our OFD exclusive range"
let py_outside = run.capture --text python3 $fcntl_py try $fc sh 20 5
assert (py_outside.status.exit_code() ?? -99) == 0, "a POSIX fcntl reader outside our OFD range is allowed"
fs.set_range(ofd, 0, 10, .Unlocked)?
ofd.close()?

print f"handle_probe: FsFile positioned io, identity, resize, sync, close, OFD range locks, child-process and POSIX fcntl interop ({sys})"
