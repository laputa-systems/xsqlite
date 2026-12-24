let dir = p".work/tmp/probes/shm"
dir.mkdir() ?? { |_| () }
let shm = dir / "wal.shm"
shm.unlink() ?? { |_| () }
let size = 32768
bytes.resize(shm, size, create: true)?
let fd = unix.open_fd(shm, write: true)?
let _ = unix.seek_fd(fd, 0)?
let _ = unix.write_all_fd(fd, bytes.from_text("WAL1"))?
let info = unix.fd_stat(fd)?
assert info.size == size, "synthetic shm file size"
assert bytes.read_at(shm, 0, 4)?.hex() == "57414c31", "header visible by path while descriptor open"
let exe = applet.current_exe()?
let child = process.script_path()?.parent() / "helpers" / "shm_child.xsh"
let out = run.capture --text $exe $child $shm
assert (out.status.exit_code() ?? -99) == 0, "shm child succeeds"
assert out.stdout.find("shm_child ok") != null, "shm child reports success"
let _ = unix.seek_fd(fd, 8)?
let seen = unix.read_fd(fd, 5)?
assert seen.hex() == "6368696c64", "child write visible through held parent descriptor"
let whole = fs.lock(shm, nonblocking: true)?
assert fs.lock_identity(whole)?.ino == info.ino, "whole-object lock identifies shm file"
fs.unlock(whole)?
unix.close_fd(fd)?

print "shm_probe: file-backed shared region via positioned IO and whole-object lock; no mmap API"
