let dir = p".work/tmp/probes/io"
dir.mkdir() ?? { |_| () }
let f = dir / "data.bin"
f.unlink() ?? { |_| () }

let w0 = bytes.write_at(f, 0, bytes.from_text("hello"), create: true)?
assert w0 == 5, "write_at create returns byte count"
assert bytes.read_at(f, 0, 5)?.hex() == "68656c6c6f", "read_at exact read"
assert bytes.read_at(f, 0, 0)?.len() == 0, "read_at zero length"
let short_err = bytes.read_at(f, 0, 6)
let short_msg = match short_err { Ok(_) => "", Err(e) => e.message }
assert short_err is Err(_), "read_at past EOF is an error"
assert short_msg.find("failed to fill") != null, "read_at reports short read failure"
let past_err = bytes.read_at(f, 10, 1)
assert past_err is Err(_), "read_at past EOF offset errors"

let wm = bytes.write_at(f, 2, bytes.from_text("XYZ"))?
assert wm == 3, "write_at middle count"
assert bytes.read_at(f, 0, 5)?.hex() == "686558595a", "write_at middle keeps length"
assert fs.stat(f)?.size == 5, "middle write does not extend"

let we = bytes.write_at(f, 10, bytes.from_text("END"))?
assert we == 3, "write_at extend count"
let extended = bytes.read_at(f, 0, 13)?
assert extended.hex() == "686558595a0000000000454e44", "write_at past EOF zero-fills gap"
assert fs.stat(f)?.size == 13, "write_at past EOF extends size"

bytes.resize(f, 8)?
assert fs.stat(f)?.size == 8, "bytes.resize shrinks"
assert bytes.read_at(f, 0, 8)?.hex() == "686558595a000000", "shrunk bytes"
bytes.resize(f, 12)?
assert fs.stat(f)?.size == 12, "bytes.resize extends"
assert bytes.read_at(f, 0, 12)?.hex() == "686558595a00000000000000", "extension zero-fills"
f.truncate(6)?
assert fs.stat(f)?.size == 6, "Path.truncate shrinks"
assert bytes.read_at(f, 0, 6)?.hex() == "686558595a00", "truncated prefix"

let short = dir / "short.bin"
short.unlink() ?? { |_| () }
let _ = bytes.write_at(short, 0, bytes.from_text("hello"), create: true)?
let rfd = unix.open_fd(short)?
let rpos = unix.seek_fd(rfd, 3)?
assert rpos == 3, "seek_fd returns position"
let tail = unix.read_fd(rfd, 10)?
assert tail.hex() == "6c6f", "read_fd returns short read before EOF"
let eof = unix.read_fd(rfd, 10)?
assert eof.len() == 0, "read_fd returns empty at EOF"
let rpos0 = unix.seek_fd(rfd, 0)?
assert rpos0 == 0, "seek_fd to start"
assert unix.read_fd(rfd, 3)?.hex() == "68656c", "read_fd bounded chunk"
assert unix.read_fd(rfd, 10)?.hex() == "6c6f", "read_fd remainder"
unix.close_fd(rfd)?

let many = dir / "many.bin"
many.unlink() ?? { |_| () }
bytes.resize(many, 0, create: true)?
let fd = unix.open_fd(many, write: true)?
let id0 = unix.fd_stat(fd)?
let count = 64
for i in range(count) {
  let off = i * 4
  let se = unix.seek_fd(fd, off)?
  assert se == off, f"seek offset {off}"
  let payload = bytes.pack_be(i + 1000, 4)?
  let n = unix.write_fd(fd, payload)?
  assert n == 4, f"write_fd count {i}"
}
let id1 = unix.fd_stat(fd)?
assert id0.ino == id1.ino and id0.dev == id1.dev, "descriptor identity stable across operations"
for i in range(count) {
  let off = i * 4
  let se = unix.seek_fd(fd, off)?
  assert se == off, f"read seek {off}"
  let got = unix.read_fd(fd, 4)?
  assert got.hex() == bytes.pack_be(i + 1000, 4)?.hex(), f"descriptor readback {i}"
  let path_got = bytes.read_at(many, off as UInt, 4)?
  assert path_got.hex() == got.hex(), f"reopen by path matches descriptor {i}"
}
unix.close_fd(fd)?
assert fs.stat(many)?.size == 256, "descriptor-written length"
assert bytes.read_at(many, 252, 4)?.hex() == bytes.pack_be(1063, 4)?.hex(), "reopen after close sees last record"

let a = dir / "a.bin"
let b = dir / "b.bin"
let t = dir / "tmp.bin"
a.unlink() ?? { |_| () }
b.unlink() ?? { |_| () }
t.unlink() ?? { |_| () }
a.write(bytes.from_text("old-inode"))?
let ofd = unix.open_fd(a, write: true)?
let old_st = unix.fd_stat(ofd)?
t.write(bytes.from_text("new-inode"))?
t.rename(to: b)?
b.rename(to: a, overwrite: true)?
let new_st = fs.stat(a)?
assert old_st.ino != new_st.ino, "rename replacement changes inode"
assert bytes.read_at(a, 0, 9)?.hex() == "6e65772d696e6f6465", "reopen by path follows renamed replacement"
let wold = unix.write_fd(ofd, bytes.from_text("OLD"))?
assert wold == 3, "write through old descriptor"
let p0 = unix.seek_fd(ofd, 0)?
let old_read = unix.read_fd(ofd, 9)?
assert p0 == 0 and old_read.hex() == "4f4c442d696e6f6465", "old descriptor keeps old inode"
assert bytes.read_at(a, 0, 9)?.hex() == "6e65772d696e6f6465", "path keeps replacement inode"
unix.close_fd(ofd)?

let c = dir / "c.bin"
c.unlink() ?? { |_| () }
c.write(bytes.from_text("unlinked-data"))?
let cfd = unix.open_fd(c)?
c.unlink()?
assert (c.exists() ?? true) == false, "unlink removes directory entry"
let cp = unix.seek_fd(cfd, 0)?
let cdata = unix.read_fd(cfd, 64)?
assert cp == 0 and cdata.hex() == "756e6c696e6b65642d64617461", "open descriptor survives unlink"
unix.close_fd(cfd)?

print "io_probe: positioned read/write, extend, truncate, short read via fd, held descriptor, rename identity"
