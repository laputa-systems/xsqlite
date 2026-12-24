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

let dir = p".work/tmp/shm/run/control"
dir.mkdir() ?? { |_| () }
let db = dir / "w.db"
let shm = dir / "w.db-shm"
let wal = dir / "w.db-wal"
let lready = dir / "lock.ready"
let lrelease = dir / "lock.release"
let helper = p".work/tmp/shm/bin/shm_helper"
for p in [db, shm, wal, lready, lrelease] {
  p.unlink() ?? { |_| () }
}

let prep = run.capture --text $helper prepare $db 6 64
assert (prep.status.exit_code() ?? -99) == 0, f"prepare failed: {prep.stderr}"
let scan = wal_lib.scan_wal(wal)?
let commits = [fr for fr in scan.frames if fr.n_truncate != 0]
let final_mx = commits[commits.len() - 1].frame
let mark_k = commits[2].frame
assert mark_k > 0 and mark_k < final_mx, f"control mark_k={mark_k} final_mx={final_mx}"

let h = wal_lib.parse_index_hdr(bytes.read_at(shm, 0, 48)?)
assert h.checksum_ok, "control baseline header checksum"
assert wal_lib.wal_agreement(wal, h)? == "ok", "control baseline agreement"

let different = wal_lib.encode_index_hdr(
  h.i_version, h.i_change + 1, h.is_init, h.big_end_cksum, h.sz_page_raw,
  h.mx_frame, h.n_page, h.frame_cksum0, h.frame_cksum1, h.salt,
)
let torn_detected = h.raw.hex() != different.hex()

let bad_ck = wal_lib.parse_index_hdr(bytes.concat([different.slice(0, 40), h.raw.slice(40, 8)]))
let checksum_detected = !bad_ck.checksum_ok

let backwards_detected = wal_lib.is_backwards(
  h.salt.hex(), h.mx_frame, h.i_change, h.salt.hex(), h.mx_frame - 1, h.i_change,
)

let bad_hdr = wal_lib.parse_index_hdr(wal_lib.encode_index_hdr(
  h.i_version, h.i_change, h.is_init, h.big_end_cksum, h.sz_page_raw,
  h.mx_frame, h.n_page + 1, h.frame_cksum0, h.frame_cksum1, h.salt,
))
assert bad_hdr.checksum_ok, "injected header still checksum-valid"
let agree_bad = wal_lib.wal_agreement(wal, bad_hdr)?
let disagree_detected = agree_bad != "ok"

let lock = spawn run $helper lock_hold $shm $lready $lrelease 5000 "128:1:shared" ?
defer { lrelease.write("r\n") ?? { |_| () } }
wait_file(lready, "control lock")
let lready_text = lready.read_text()?
assert lready_text.find("ready") != null, "control lock acquired"
let wm = bytes.write_at(shm, 104, bytes.pack_le(mark_k, 4)?)?
assert wm == 4, "control pwrite unlocked mark"
let ck = run.capture --text $helper checkpoint $db PASSIVE
let ck_exit = ck.status.exit_code() ?? -99
let ck_text = ck.stdout.trim()
let ck_done = parse_field(ck_text, "checkpointed")
lrelease.write("r\n")?
let lock_status = wait lock?
let mark_violation_detected = ck_exit == 0 and ck_done > mark_k and lock_status.ok

let holds = torn_detected and checksum_detected and backwards_detected and disagree_detected and mark_violation_detected
var status = "fails"
if holds {
  status = "holds"
}
let detail = f"torn_detected={torn_detected} checksum_detected={checksum_detected} backwards_detected={backwards_detected} disagree_detected={disagree_detected} disagree_reason={agree_bad} unlocked_mark_k={mark_k} unlocked_checkpointed={ck_done} mark_violation_detected={mark_violation_detected} ckpt=[{ck_text}]"
print f"RESULT\tcontrol\t{status}\t{detail}"
