use wal_lib

pure parse_field(text: Str, key: Str) -> Int {
  let toks = text.trim().fields()
  var value = -1
  var i = 0
  while i + 1 < toks.len() {
    if toks[i] == key {
      value = toks[i + 1] as Int
      break
    }
    i += 2
  }
  value
}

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

pure min_int(a: Int, b: Int) -> Int {
  if a < b { a } else { b }
}

let base = p".work/tmp/shm/run/check3"
base.mkdir() ?? { |_| () }
let helper = p".work/tmp/shm/bin/shm_helper"

let fdir = base / "forward"
fdir.mkdir() ?? { |_| () }
let fdb = fdir / "w.db"
let fshm = fdir / "w.db-shm"
let fwal = fdir / "w.db-wal"
let flready = fdir / "lock.ready"
let flrelease = fdir / "lock.release"
for p in [fdb, fshm, fwal, flready, flrelease] {
  p.unlink() ?? { |_| () }
}
let fprep = run.capture --text $helper prepare $fdb 6 64
assert (fprep.status.exit_code() ?? -99) == 0, f"forward prepare failed: {fprep.stderr}"
let fscan = wal_lib.scan_wal(fwal)?
let fcommits = [fr for fr in fscan.frames if fr.n_truncate != 0]
assert fcommits.len() >= 4, f"forward commits {fcommits.len()}"
let final_mx = fcommits[fcommits.len() - 1].frame
let mark_k = fcommits[2].frame
assert mark_k > 0 and mark_k < final_mx, f"mark_k={mark_k} final_mx={final_mx}"

let fl = spawn run $helper lock_hold $fshm $flready $flrelease 5000 "128:1:shared" "124:1:shared" ?
defer { flrelease.write("r\n") ?? { |_| () } }
wait_file(flready, "forward lock")
let flready_text = flready.read_text()?
assert flready_text.find("ready") != null, "forward lock acquired"
let fwmark = bytes.write_at(fshm, 104, bytes.pack_le(mark_k, 4)?)?
assert fwmark == 4, "forward pwrite aReadMark[1]"
let fck = run.capture --text $helper checkpoint $fdb PASSIVE
let fck_exit = fck.status.exit_code() ?? -99
let fck_text = fck.stdout.trim()
let fck_log = parse_field(fck_text, "log")
let fck_done = parse_field(fck_text, "checkpointed")
let fnb_raw = bytes.read_at(fshm, 96, 4)?
let f_nbackfill = bytes.unpack_le(fnb_raw, 4, 0)?
flrelease.write("r\n")?
let fl_status = wait fl?
let forward_holds = fck_exit == 0 and fck_done >= 0 and fck_done <= mark_k and f_nbackfill <= mark_k and fck_log == final_mx and fl_status.ok

let bdir = base / "baseline"
bdir.mkdir() ?? { |_| () }
let bdb = bdir / "w.db"
let bshm = bdir / "w.db-shm"
let bwal = bdir / "w.db-wal"
let blready = bdir / "lock.ready"
let blrelease = bdir / "lock.release"
for p in [bdb, bshm, bwal, blready, blrelease] {
  p.unlink() ?? { |_| () }
}
let bprep = run.capture --text $helper prepare $bdb 6 64
assert (bprep.status.exit_code() ?? -99) == 0, f"baseline prepare failed: {bprep.stderr}"
let bscan = wal_lib.scan_wal(bwal)?
let bcommits = [fr for fr in bscan.frames if fr.n_truncate != 0]
let bfinal_mx = bcommits[bcommits.len() - 1].frame
let bl = spawn run $helper lock_hold $bshm $blready $blrelease 5000 "128:1:shared" ?
defer { blrelease.write("r\n") ?? { |_| () } }
wait_file(blready, "baseline lock")
let bck = run.capture --text $helper checkpoint $bdb PASSIVE
let bck_exit = bck.status.exit_code() ?? -99
let bck_text = bck.stdout.trim()
let bck_done = parse_field(bck_text, "checkpointed")
let bnb_raw = bytes.read_at(bshm, 96, 4)?
let b_nbackfill = bytes.unpack_le(bnb_raw, 4, 0)?
blrelease.write("r\n")?
let bl_status = wait bl?
let baseline_holds = bck_exit == 0 and bck_done == bfinal_mx and b_nbackfill == bfinal_mx and bfinal_mx > mark_k and bl_status.ok

let rdir = base / "reverse"
rdir.mkdir() ?? { |_| () }
let rdb = rdir / "w.db"
let rshm = rdir / "w.db-shm"
let rwal = rdir / "w.db-wal"
let rhready = rdir / "reader.ready"
let rhrelease = rdir / "reader.release"
let rlready = rdir / "lock.ready"
let rlrelease = rdir / "lock.release"
let rckready = rdir / "ckpt.ready"
let rckrelease = rdir / "ckpt.release"
for p in [rdb, rshm, rwal, rhready, rhrelease, rlready, rlrelease, rckready, rckrelease] {
  p.unlink() ?? { |_| () }
}
let rprep = run.capture --text $helper prepare $rdb 2 64
assert (rprep.status.exit_code() ?? -99) == 0, f"reverse prepare failed: {rprep.stderr}"
let rscan = wal_lib.scan_wal(rwal)?
let rcommits = [fr for fr in rscan.frames if fr.n_truncate != 0]
let reader_mx = rcommits[rcommits.len() - 1].frame
let rh = spawn run $helper reader_hold $rdb $rhready $rhrelease ?
defer { rhrelease.write("r\n") ?? { |_| () } }
wait_file(rhready, "reader_hold ready")
let rh_count = parse_field(rhready.read_text()?, "count")
let rw = run.capture --text $helper writer_once $rdb 3
assert (rw.status.exit_code() ?? -99) == 0, f"writer_once failed: {rw.stderr}"
let rshm_hdr_raw = bytes.read_at(rshm, 0, 48)?
let rshm_hdr = wal_lib.parse_index_hdr(rshm_hdr_raw)
assert rshm_hdr.checksum_ok, "reverse shm header checksum"
let later_mx = rshm_hdr.mx_frame
let rl = spawn run $helper lock_hold $rshm $rlready $rlrelease 5000 "128:1:shared" "121:1:excl" ?
defer { rlrelease.write("r\n") ?? { |_| () } }
wait_file(rlready, "reverse ckpt lock")
let rlready_text = rlready.read_text()?
assert rlready_text.find("ready") != null, "reverse ckpt lock acquired"
let marks_raw = bytes.read_at(rshm, 100, 20)?
var busy_slots = 0
var mark_seen = ""
var safe_frame = later_mx
for i in range(4) {
  let slot = i + 1
  let mark_i = bytes.unpack_le(marks_raw, 4, (slot * 4) as UInt)?
  let slot_byte = 123 + slot
  let probe = run.capture --text $helper lock_try $rshm $slot_byte 1 "excl"
  let pexit = probe.status.exit_code() ?? -99
  if pexit == 1 {
    busy_slots += 1
    mark_seen = f"{mark_seen}{slot}:{mark_i},"
    safe_frame = min_int(safe_frame, mark_i)
  }
}
rlrelease.write("r\n")?
let rl_status = wait rl?
rhrelease.write("r\n")?
let rh_status = wait rh?
let reverse_holds = busy_slots >= 1 and safe_frame < later_mx and safe_frame == reader_mx and rh_count == 2 and rl_status.ok and rh_status.ok
let forward_status = if forward_holds { "holds" } else { "fails" }
let baseline_status = if baseline_holds { "holds" } else { "fails" }
let reverse_status = if reverse_holds { "holds" } else { "fails" }
let both_hold = forward_holds and baseline_holds and reverse_holds
var status = "fails"
if both_hold {
  status = "holds"
}
let detail = f"forward={forward_status} mark_k={mark_k} final_mx={final_mx} ckpt=[{fck_text}] shm_nBackfill={f_nbackfill} baseline={baseline_status} baseline_final_mx={bfinal_mx} baseline_ckpt=[{bck_text}] baseline_nBackfill={b_nbackfill} reverse={reverse_status} reader_count={rh_count} reader_mx={reader_mx} later_mx={later_mx} busy_slots={busy_slots} marks=[{mark_seen}] positioned_safe_frame={safe_frame}"
print f"RESULT\t3\t{status}\t{detail}"
