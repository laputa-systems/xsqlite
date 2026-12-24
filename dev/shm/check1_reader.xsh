use wal_lib

let dir = p".work/tmp/shm/run/check1"
dir.mkdir() ?? { |_| () }
let db = dir / "w.db"
let shm = dir / "w.db-shm"
let wal = dir / "w.db-wal"
let ready = dir / "writer.ready"
let stop = dir / "writer.stop"
let wsummary = dir / "writer.summary"
let helper = p".work/tmp/shm/bin/shm_helper"

db.unlink() ?? { |_| () }
shm.unlink() ?? { |_| () }
wal.unlink() ?? { |_| () }
ready.unlink() ?? { |_| () }
stop.unlink() ?? { |_| () }
wsummary.unlink() ?? { |_| () }

let writer = spawn run $helper writer $db $ready $stop $wsummary 1000000 ?
defer { stop.write("stop\n") ?? { |_| () } }

var ready_seen = false
for i in range(1000) {
  if ready.exists() ?? false {
    ready_seen = true
    break
  }
  time.sleep(5ms)?
}
assert ready_seen, "check1 writer ready"

var torn = 0
var checksum_rejected = 0
var malformed = 0
var version_rejected = 0
var accepted = 0
var backwards = 0
var disagree = 0
var first_disagree = ""
var have_prev = false
var prev_salt = ""
var prev_mx = 0
var prev_ic = 0
var min_mx = -1
var max_mx = -1
var max_ic = 0
var iterations = 0
let start = time.now()

while iterations < 80000 and time.now() - start < 1200 {
  let b1 = bytes.read_at(shm, 0, 48)?
  let b2 = bytes.read_at(shm, 48, 48)?
  iterations += 1
  if b1.hex() != b2.hex() {
    torn += 1
    continue
  }
  let hdr = wal_lib.parse_index_hdr(b1)
  if hdr.is_init == 0 {
    malformed += 1
    continue
  }
  if !hdr.checksum_ok {
    checksum_rejected += 1
    continue
  }
  if hdr.i_version != 3007000 {
    version_rejected += 1
    continue
  }
  accepted += 1
  if min_mx < 0 or hdr.mx_frame < min_mx {
    min_mx = hdr.mx_frame
  }
  if hdr.mx_frame > max_mx {
    max_mx = hdr.mx_frame
  }
  if hdr.i_change > max_ic {
    max_ic = hdr.i_change
  }
  let salt_hex = hdr.salt.hex()
  if have_prev {
    if wal_lib.is_backwards(prev_salt, prev_mx, prev_ic, salt_hex, hdr.mx_frame, hdr.i_change) {
      backwards += 1
    }
  }
  have_prev = true
  prev_salt = salt_hex
  prev_mx = hdr.mx_frame
  prev_ic = hdr.i_change
  match wal_lib.wal_agreement(wal, hdr) {
    Ok(result) => {
      if result != "ok" {
        disagree += 1
        if first_disagree == "" {
          first_disagree = result
        }
      }
    }
    Err(_) => {
      disagree += 1
      if first_disagree == "" {
        first_disagree = "read_error"
      }
    }
  }
}

stop.write("stop\n")?
let writer_status = wait writer?
let wdetail = wsummary.read_text()?.trim()
let holds = accepted > 0 and backwards == 0 and disagree == 0 and writer_status.ok and max_mx > min_mx
var status = "fails"
if holds {
  status = "holds"
}
let detail = f"torn={torn} checksum_rejected={checksum_rejected} malformed={malformed} version_rejected={version_rejected} accepted={accepted} backwards={backwards} disagree={disagree} distinct_mx_span={min_mx}..{max_mx} max_ic={max_ic} iterations={iterations} first_disagree={first_disagree} writer={wdetail} writer_ok={writer_status.ok}"
print f"RESULT\t1\t{status}\t{detail}"
