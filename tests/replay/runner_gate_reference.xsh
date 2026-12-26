##! Reference checks for the replay runner's strict gate: a pinned clock script passes strict and reports clock=pinned; a divergent pinned script fails strict and is classified divergent. Kept out of `xsht test` because it spawns the runner and both drivers, which the per-test timeout cannot bound on a loaded host.

use fs
use path
use process

type RunnerRun = {code: Int, output: Str}

proc require(ok: Bool, message: Str) {
  if !ok { fail message }
}

proc run_replay_runner(arguments: List[Str]) -> Result[RunnerRun] {
  var argv: List[Str] = [".work/tools/xsh", "dev/replay/run.xsh"]
  for item in arguments {
    argv += [item]
  }
  let command = process.command_argv(p".work/tools/xsh", argv)
  let captured = process.capture(command)?
  let stdout = captured.stdout.utf8()?
  let stderr = captured.stderr.utf8()?
  Ok(RunnerRun(code: captured.status.exit_code() ?? -1, output: stdout + stderr))
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let temp = fs.tempdir_in(base)?
  defer { temp.close()? }
  let dir = path.absolute(temp.host_path()?)? 
  let clean_path = dir / "clock.sql"
  clean_path.write_atomic("CREATE TABLE t (id INTEGER PRIMARY KEY, at TEXT DEFAULT (datetime('now')));\nINSERT INTO t(id) VALUES (1);\nSELECT id, at, CURRENT_TIMESTAMP, CURRENT_DATE FROM t;\n")?
  let first = run_replay_runner(["--strict", dir.display()])?
  require(first.code == 0, f"pinned clock replay failed strict: {first.output}")
  require(first.output.find("clock=pinned") != null, "pinned replay reports clock=pinned")
  require(first.output.find("replay strict: PASS") != null, "pinned replay passes strict")
  let diverge_dir = dir / "diverge"
  diverge_dir.mkdir()?
  (diverge_dir / "clock_diverges.sql").write_atomic("CREATE TABLE t (id INTEGER PRIMARY KEY, at TEXT DEFAULT (datetime('now')));\nINSERT INTO t(id) VALUES (1);\nSELECT id, hex(randomblob(32)) FROM t;\n")?
  let diverged = run_replay_runner(["--strict", diverge_dir.display()])?
  require(diverged.code != 0, "divergent pinned-clock replay must fail strict")
  require(diverged.output.find("clock=pinned") != null, "divergent pinned replay still reports clock=pinned")
  require(diverged.output.find("replay strict: FAILED") != null, "divergent pinned replay reports strict failure")
  require(diverged.output.find("divergent") != null, "divergent pinned replay is classified divergent")
  print "runner gate reference ok"
}
