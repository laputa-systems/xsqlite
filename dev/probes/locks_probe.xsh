let dir = p".work/tmp/probes/locks"
dir.mkdir() ?? { |_| () }
let sys = system.uname()?.sysname
let is_darwin = sys == "Darwin"
let would_block_errno = if is_darwin { 35 } else { 11 }
let eloop_errno = if is_darwin { 62 } else { 40 }
let exe = applet.current_exe()?
let helpers = process.script_path()?.parent() / "helpers"
let try_child = helpers / "lock_try.xsh"
let hold_child = helpers / "lock_hold.xsh"
let fcntl_py = helpers / "fcntl_ops.py"
let pending = 1073741824

let lp = dir / "exclusive.lock"
lp.unlink() ?? { |_| () }
assert (lp.exists() ?? true) == false, "lock file absent before lock"
let held = fs.lock(lp, nonblocking: true)?
assert (lp.exists() ?? false) == true, "fs.lock creates missing path"
let id = fs.lock_identity(held)?
let st = fs.stat(lp)?
assert id.dev == st.dev and id.ino == st.ino, "lock_identity matches fs.stat"
assert st.kind == "file", "lock path is regular file"
let second = fs.lock(lp, nonblocking: true)
assert second is Err(_), "second exclusive lock in same process is blocked"
if let Err(e) = second {
  assert e is WouldBlock, "blocked lock carries WouldBlock facet"
  let en = e.errno ?? -1
  assert en == would_block_errno, f"blocked lock errno {would_block_errno}"
}
let shared_while_excl = fs.lock(lp, shared: true, nonblocking: true)
assert shared_while_excl is Err(_), "shared lock blocked by exclusive holder"
fs.unlock(held)?
let after = fs.lock(lp, nonblocking: true)?
let after_id = fs.lock_identity(after)?
assert after_id.ino == st.ino, "lock reacquired after unlock"
fs.unlock(after)?

with sh = fs.lock(lp, shared: true, nonblocking: true)? {
  let sh2 = fs.lock(lp, shared: true, nonblocking: true)
  assert sh2 is Ok(_), "shared locks coexist"
  if let Ok(sh2_held) = sh2 {
    fs.unlock(sh2_held)?
  }
  let ex_with_sh = fs.lock(lp, nonblocking: true)
  assert ex_with_sh is Err(_), "exclusive blocked by shared holder"
}
let after_sh = fs.lock(lp, nonblocking: true)?
fs.unlock(after_sh)?

let dir_lock = fs.lock(dir, nonblocking: true)?
let dir_id = fs.lock_identity(dir_lock)?
let dir_st = fs.stat(dir)?
assert dir_id.dev == dir_st.dev and dir_id.ino == dir_st.ino, "directory lock identity"
fs.unlock(dir_lock)?

let link = dir / "link.lock"
link.unlink() ?? { |_| () }
link.symlink(to: lp) ?? { |_| () }
let sym = fs.lock(link, nonblocking: true)
assert sym is Err(_), "symlink lock refused"
if let Err(e) = sym {
  let en = e.errno ?? -1
  assert en == eloop_errno, f"symlink lock errno {eloop_errno}"
  assert e.message.find("symlink") != null, "symlink lock names symlink"
}
link.unlink() ?? { |_| () }

with held_proc = fs.lock(lp)? {
  let blocked = run.capture --text $exe $try_child $lp
  assert (blocked.status.exit_code() ?? -99) == 1, "child exclusive blocked while held"
  assert blocked.stdout.find("blocked") != null, "child reports blocked"
  let blocked_sh = run.capture --text $exe $try_child $lp shared
  assert (blocked_sh.status.exit_code() ?? -99) == 1, "child shared blocked by exclusive holder"
}
let free = run.capture --text $exe $try_child $lp
assert (free.status.exit_code() ?? -99) == 0, "child acquires after release"
assert free.stdout.find("acquired") != null, "child reports acquired"

with sh_proc = fs.lock(lp, shared: true)? {
  let child_sh = run.capture --text $exe $try_child $lp shared
  assert (child_sh.status.exit_code() ?? -99) == 0, "child shared allowed beside shared holder"
  let child_ex = run.capture --text $exe $try_child $lp
  assert (child_ex.status.exit_code() ?? -99) == 1, "child exclusive blocked by shared holder"
}

let ready = dir / "hold.ready"
ready.unlink() ?? { |_| () }
let h = spawn run $exe $hold_child $lp $ready ?
var seen = false
for i in range(300) {
  if ready.exists() ?? false {
    seen = true
    break
  }
  time.sleep(20ms)?
}
assert seen, "lock holder child ready"
let held_by_child = run.capture --text $exe $try_child $lp
assert (held_by_child.status.exit_code() ?? -99) == 1, "child lock blocks another process"
process.kill(h.pid, signal: "KILL")?
let killed = wait h?
assert !killed.ok, "killed lock holder did not exit cleanly"
var released = false
for i in range(300) {
  let probe = run.capture --text $exe $try_child $lp
  if (probe.status.exit_code() ?? -99) == 0 {
    released = true
    break
  }
  time.sleep(20ms)?
}
assert released, "SIGKILL releases fs.lock lock"

let ra = dir / "rename-a.lock"
let rb = dir / "rename-b.lock"
ra.unlink() ?? { |_| () }
rb.unlink() ?? { |_| () }
with held_ren = fs.lock(ra)? {
  ra.rename(to: rb)?
  let on_b = run.capture --text $exe $try_child $rb
  let on_a = run.capture --text $exe $try_child $ra
  assert (on_b.status.exit_code() ?? -99) == 1, "lock follows inode across rename"
  assert (on_a.status.exit_code() ?? -99) == 0, "new inode at old path is lockable"
}
ra.unlink() ?? { |_| () }
rb.unlink() ?? { |_| () }

let fc = dir / "fcntl.lock"
fc.unlink() ?? { |_| () }
bytes.resize(fc, 0, create: true)?
with xsh_ex = fs.lock(fc)? {
  let r_whole = run.capture --text python3 $fcntl_py try $fc ex 0 0
  let r_pending = run.capture --text python3 $fcntl_py try $fc ex $pending 1
  if is_darwin {
    assert (r_whole.status.exit_code() ?? -99) == 1, "macOS flock exclusive blocks fcntl whole-file"
    assert (r_pending.status.exit_code() ?? -99) == 1, "macOS flock exclusive blocks fcntl pending byte"
  } else {
    assert (r_whole.status.exit_code() ?? -99) == 0, "Linux flock exclusive independent of fcntl whole"
    assert (r_pending.status.exit_code() ?? -99) == 0, "Linux flock exclusive independent of fcntl pending"
  }
}
with xsh_sh = fs.lock(fc, shared: true)? {
  let r_sh = run.capture --text python3 $fcntl_py try $fc sh 0 0
  let r_ex = run.capture --text python3 $fcntl_py try $fc ex 0 0
  assert (r_sh.status.exit_code() ?? -99) == 0, "shared holder allows fcntl shared lock"
  if is_darwin {
    assert (r_ex.status.exit_code() ?? -99) == 1, "macOS flock shared blocks fcntl exclusive"
  } else {
    assert (r_ex.status.exit_code() ?? -99) == 0, "Linux flock shared independent of fcntl exclusive"
  }
}

let py_ready = dir / "py.ready"
py_ready.unlink() ?? { |_| () }
let ph = spawn run python3 $fcntl_py hold $fc sh $pending 1 $py_ready ?
var py_seen = false
for i in range(300) {
  if py_ready.exists() ?? false {
    py_seen = true
    break
  }
  time.sleep(20ms)?
}
assert py_seen, "python fcntl holder ready"
let xsh_sh_under_fcntl_sh = fs.lock(fc, shared: true, nonblocking: true)
let xsh_ex_under_fcntl_sh = fs.lock(fc, nonblocking: true)
if is_darwin {
  assert xsh_sh_under_fcntl_sh is Ok(_), "macOS fcntl shared pending allows flock shared"
  assert xsh_ex_under_fcntl_sh is Err(_), "macOS fcntl shared pending blocks flock exclusive"
} else {
  assert xsh_sh_under_fcntl_sh is Ok(_), "Linux fcntl shared allows flock shared"
  assert xsh_ex_under_fcntl_sh is Ok(_), "Linux fcntl shared independent of flock exclusive"
}
if let Ok(hand) = xsh_sh_under_fcntl_sh {
  fs.unlock(hand)?
}
process.kill(ph.pid, signal: "KILL")?
let py_killed = wait ph?
assert !py_killed.ok, "python fcntl holder killed"

py_ready.unlink() ?? { |_| () }
let pe = spawn run python3 $fcntl_py hold $fc ex $pending 1 $py_ready ?
var pe_seen = false
for i in range(300) {
  if py_ready.exists() ?? false {
    pe_seen = true
    break
  }
  time.sleep(20ms)?
}
assert pe_seen, "python fcntl exclusive holder ready"
let xsh_under_fcntl_ex = fs.lock(fc, nonblocking: true)
if is_darwin {
  assert xsh_under_fcntl_ex is Err(_), "macOS fcntl exclusive pending blocks flock exclusive"
} else {
  assert xsh_under_fcntl_ex is Ok(_), "Linux fcntl exclusive independent of flock exclusive"
}
if let Ok(hand) = xsh_under_fcntl_ex {
  fs.unlock(hand)?
}
process.kill(pe.pid, signal: "KILL")?
let pe_killed = wait pe?
assert !pe_killed.ok, "python fcntl exclusive holder killed"

print f"locks_probe: flock whole-object lock, identity, two processes, SIGKILL release, fcntl interaction branch ({sys})"
