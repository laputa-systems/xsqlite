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

let dir = p".work/tmp/shm/run/check5"
dir.mkdir() ?? { |_| () }
let helper = p".work/tmp/shm/bin/shm_helper"
let grow = dir / "grow.shm"
let gready = dir / "grow.ready"
let grelease = dir / "grow.release"
let gsummary = dir / "grow.summary"
let trunc = dir / "trunc.shm"
let tsummary = dir / "trunc.summary"
let past = dir / "past.shm"
let psummary = dir / "past.summary"
for p in [grow, gready, grelease, gsummary, trunc, tsummary, past, psummary] {
  p.unlink() ?? { |_| () }
}

bytes.resize(grow, 32768, create: true)?
let w0 = bytes.write_at(grow, 0, bytes.from_ints([17])?)?
assert w0 == 1, "init byte 0"
let w1 = bytes.write_at(grow, 32767, bytes.from_ints([34])?)?
assert w1 == 1, "init last byte"

let probe = spawn run $helper map_grow_probe $grow $gready $grelease $gsummary ?
defer { grelease.write("r\n") ?? { |_| () } }
wait_file(gready, "map_grow_probe ready")
let gready_text = gready.read_text()?
assert gready_text.find("ready") != null, "map_grow_probe holds mapping"

let zero = bytes.from_ints([0])?
for i in range(7) {
  let page = 8 + i
  let off = page * 4096 + 4095
  let wn = bytes.write_at(grow, off as UInt, zero)?
  assert wn == 1, "extend page boundary"
}
let marker = bytes.write_at(grow, 65535, bytes.from_ints([90])?)?
assert marker == 1, "extend final page marker"
let gstat = fs.stat(grow)?
grelease.write("r\n")?
let probe_status = wait probe?
let gtext = gsummary.read_text()?.trim()
let growth_ok = probe_status.ok and gstat.size == 65536 and gtext.find("ok=1") != null and gtext.find("region1_last=90") != null

bytes.resize(trunc, 65536, create: true)?
let trunc_out = run.capture --text $helper sigbus_probe $trunc truncate $tsummary
let trunc_exit = trunc_out.status.exit_code() ?? -99
let ttext = tsummary.read_text()?.trim()
let trunc_sigbus = trunc_exit == 0 and ttext.find("sigbus=1") != null

bytes.resize(past, 32768, create: true)?
let past_out = run.capture --text $helper sigbus_probe $past map_past_eof $psummary
let past_exit = past_out.status.exit_code() ?? -99
let ptext = psummary.read_text()?.trim()
let past_sigbus = past_exit == 0 and ptext.find("sigbus=1") != null

let holds = growth_ok and trunc_sigbus
var status = "fails"
if holds {
  status = "holds"
}
let detail = f"growth_ok={growth_ok} size={gstat.size} growth=[{gtext}] trunc_sigbus={trunc_sigbus} trunc=[{ttext}] map_past_eof_sigbus={past_sigbus} past=[{ptext}]"
print f"RESULT\t5\t{status}\t{detail}"
