let dir = p".work/tmp/probes/cancellation"
dir.mkdir() ?? { |_| () }

let t0 = time.monotonic()?
let sleep_deadline = within 60ms { time.sleep(5s)? }
let t1 = time.monotonic()?
assert sleep_deadline is Err(_), "within deadline stops sleep"
if let Err(e) = sleep_deadline {
  assert e is Timeout, "sleep deadline carries Timeout"
  assert e.message.find("did not finish") != null, "deadline message names duration"
}
assert (t1 - t0) < 1000000000, "sleep deadline returns promptly"

let l0 = time.monotonic()?
var loop_acc = 0
let loop_deadline = within 40ms {
  for i in range(1000000000) {
    loop_acc += i
  }
}
let l1 = time.monotonic()?
assert loop_deadline is Err(_), "within deadline interrupts a loop"
if let Err(e) = loop_deadline {
  assert e is Timeout, "loop deadline carries Timeout"
}
assert (l1 - l0) < 1000000000, "loop deadline returns promptly"

let r0 = time.monotonic()?
let run_deadline = try run.capture --text --timeout=60ms /bin/sleep 5
let r1 = time.monotonic()?
assert run_deadline is Err(_), "run --timeout stops child"
if let Err(e) = run_deadline {
  assert e is Timeout, "run timeout carries Timeout"
}
assert (r1 - r0) < 1000000000, "run timeout returns promptly"

let h1 = spawn run /bin/sleep 5 ?
let w0 = process.wait_timeout([h1], 50ms)?
assert w0 == null, "wait_timeout returns null before completion"
let cancelled = h1.cancel(signal: "TERM", kill_after: 200ms)
assert cancelled is Ok(_), "ProcessHandle.cancel succeeds"

let h2 = spawn run /bin/sleep 5 ?
process.kill(h2.pid, signal: "TERM")?
let kst = wait h2?
assert !kst.ok, "killed child status is not ok"

let exe = applet.current_exe()?
let child = process.script_path()?.parent() / "helpers" / "cancel_child.xsh"
let marker = dir / "cancel_marker.txt"
marker.unlink() ?? { |_| () }
let h3 = spawn run $exe $child $marker ?
var ready = false
for i in range(300) {
  if (marker.exists() ?? false) and (marker.read_text() ?? "") == "ready" {
    ready = true
    break
  }
  time.sleep(20ms)?
}
assert ready, "cancel child reached ready"
process.kill(h3.pid, signal: "TERM")?
let cst = wait h3?
let cexit = cst.exit_code() ?? -1
assert !cst.ok, "TERM-cancelled script status is not ok"
assert cexit == 3, f"TERM cancellation exits 3, got {cexit}"
assert marker.read_text()? == "cleaned", "TERM cancellation runs defer cleanup"

print "cancellation_probe: within deadline, run --timeout, wait_timeout, ProcessHandle.cancel, SIGTERM cleanup exit 3"
