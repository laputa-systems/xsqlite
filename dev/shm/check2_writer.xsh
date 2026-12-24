use wal_lib

proc wait_file(path: Path, label: Str) {
  var seen = false
  for i in range(1500) {
    if path.exists() ?? false {
      seen = true
      break
    }
    time.sleep(5ms)?
  }
  assert seen, f"timeout waiting for {label}"
}

let dir = p".work/tmp/shm/run/check2"
dir.mkdir() ?? { |_| () }
let db = dir / "w.db"
let shm = dir / "w.db-shm"
let wal = dir / "w.db-wal"
let helper = p".work/tmp/shm/bin/shm_helper"
let wready = dir / "lock.ready"
let wrelease = dir / "lock.release"
let rready = dir / "reader.ready"
let rstop = dir / "reader.stop"
let rsummary = dir / "reader.summary"
let l2ready = dir / "lock2.ready"
let l2release = dir / "lock2.release"

db.unlink() ?? { |_| () }
shm.unlink() ?? { |_| () }
wal.unlink() ?? { |_| () }
wready.unlink() ?? { |_| () }
wrelease.unlink() ?? { |_| () }
rready.unlink() ?? { |_| () }
rstop.unlink() ?? { |_| () }
rsummary.unlink() ?? { |_| () }
l2ready.unlink() ?? { |_| () }
l2release.unlink() ?? { |_| () }

let prep = run.capture --text $helper prepare $db 8 64
assert (prep.status.exit_code() ?? -99) == 0, f"prepare failed: {prep.stderr}"

shm.unlink()?
bytes.resize(shm, 32768, create: true)?
let scan = wal_lib.scan_wal(wal)?
assert scan.header.valid and scan.header.checksum_ok, "prepared WAL header valid"
let commits = [fr for fr in scan.frames if fr.n_truncate != 0]
assert commits.len() >= 5, f"need at least 5 commits, got {commits.len()}"
let page_size = scan.header.page_size
let sz_raw = wal_lib.encode_sz_page(page_size)
var big_end_cksum = 0
if scan.header.big_end {
  big_end_cksum = 1
}

let main_lock = spawn run $helper lock_hold $shm $wready $wrelease 5000 "128:1:shared" "120:1:excl" ?
defer {
  wrelease.write("r\n") ?? { |_| () }
  rstop.write("s\n") ?? { |_| () }
  l2release.write("r\n") ?? { |_| () }
}
wait_file(wready, "main lock")
let wready_text = wready.read_text()?
assert wready_text.find("ready") != null, "main lock acquired"

var slots = [0 for i in range(8192)]
let initial = commits[0]
let initial_mx = initial.frame
for i in range(initial_mx) {
  let frame_no = i + 1
  let fr = scan.frames[frame_no - 1]
  var key = (fr.pgno * 383).word_and(8191)
  while slots[key] != 0 {
    key = (key + 1).word_and(8191)
  }
  slots[key] = frame_no
  let pa = bytes.pack_le(fr.pgno, 4)?
  let ph = bytes.pack_le(frame_no, 2)?
  let wa = bytes.write_at(shm, (136 + (frame_no - 1) * 4) as UInt, pa)?
  assert wa == 4, "write aPgno"
  let wh = bytes.write_at(shm, (16384 + key * 2) as UInt, ph)?
  assert wh == 2, "write hash slot"
}

let marks0 = bytes.concat([
  bytes.pack_le(0, 4)?,
  bytes.pack_le(0, 4)?,
  bytes.pack_le(initial_mx, 4)?,
  bytes.pack_le(4294967295, 4)?,
  bytes.pack_le(4294967295, 4)?,
  bytes.pack_le(4294967295, 4)?,
])
let wm = bytes.write_at(shm, 96, marks0)?
assert wm == 24, "write nBackfill and read marks"
let wba = bytes.write_at(shm, 128, bytes.concat([bytes.pack_le(initial_mx, 4)?, bytes.pack_le(0, 4)?]))?
assert wba == 8, "write nBackfillAttempted"
let hdr0 = wal_lib.encode_index_hdr(
  3007000, 1, 1, big_end_cksum, sz_raw,
  initial_mx, initial.n_truncate, initial.cksum0, initial.cksum1, scan.header.salt,
)
let wc1 = bytes.write_at(shm, 48, hdr0)?
assert wc1 == 48, "write header copy1"
let wc0 = bytes.write_at(shm, 0, hdr0)?
assert wc0 == 48, "write header copy0"

let reader = spawn run $helper reader $db $rready $rstop $rsummary ?
wait_file(rready, "reader ready")

var prev_mx = initial_mx
var steps = 0
var readlock_failures = 0
var header_count = 1
time.sleep(10ms)?

for ci in range(commits.len() - 1) {
  let c = commits[ci + 1]
  let new_mx = c.frame
  for fi in range(new_mx - prev_mx) {
    let frame_no = prev_mx + fi + 1
    let fr = scan.frames[frame_no - 1]
    var key = (fr.pgno * 383).word_and(8191)
    while slots[key] != 0 {
      key = (key + 1).word_and(8191)
    }
    slots[key] = frame_no
    let pa = bytes.pack_le(fr.pgno, 4)?
    let ph = bytes.pack_le(frame_no, 2)?
    let wa = bytes.write_at(shm, (136 + (frame_no - 1) * 4) as UInt, pa)?
    assert wa == 4, "write appended aPgno"
    let wh = bytes.write_at(shm, (16384 + key * 2) as UInt, ph)?
    assert wh == 2, "write appended hash slot"
  }
  l2ready.unlink() ?? { |_| () }
  l2release.unlink() ?? { |_| () }
  let lock2 = spawn run $helper lock_hold $shm $l2ready $l2release 3000 "128:1:shared" "124:1:excl" ?
  wait_file(l2ready, "read lock")
  let l2txt = l2ready.read_text()?
  if l2txt.find("ready") == null {
    readlock_failures += 1
  } else {
    let mw = bytes.write_at(shm, 104, bytes.pack_le(new_mx, 4)?)?
    assert mw == 4, "write read mark"
    header_count += 1
    let hb = wal_lib.encode_index_hdr(
      3007000, header_count, 1, big_end_cksum, sz_raw,
      new_mx, c.n_truncate, c.cksum0, c.cksum1, scan.header.salt,
    )
    let w1 = bytes.write_at(shm, 48, hb)?
    assert w1 == 48, "write updated header copy1"
    let w0 = bytes.write_at(shm, 0, hb)?
    assert w0 == 48, "write updated header copy0"
    prev_mx = new_mx
    steps += 1
  }
  l2release.write("r\n")?
  let lock2_status = wait lock2?
  if !lock2_status.ok {
    readlock_failures += 1
  }
  time.sleep(25ms)?
}

rstop.write("s\n")?
let reader_status = wait reader?
let rtxt = rsummary.read_text()?.trim()
wrelease.write("r\n")?
let main_status = wait main_lock?
let integ = run.capture --text $helper integrity $db
let integ_exit = integ.status.exit_code() ?? -99
let integ_out = integ.stdout.trim()
let reader_ok = rtxt.find("ok=1") != null
let holds = steps >= 2 and readlock_failures == 0 and main_status.ok and reader_status.ok and reader_ok and integ_exit == 0 and integ_out.find("ok=1") != null
var status = "fails"
if holds {
  status = "holds"
}
let detail = f"steps={steps} header_count={header_count} readlock_failures={readlock_failures} reader_ok={reader_ok} reader=[{rtxt}] integrity_exit={integ_exit} integrity=[{integ_out}] main_ok={main_status.ok} reader_proc_ok={reader_status.ok}"
print f"RESULT\t2\t{status}\t{detail}"
