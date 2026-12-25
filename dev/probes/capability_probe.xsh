let sys = system.uname()?.sysname
let is_darwin = sys == "Darwin"
let exe = applet.current_exe()?
let script = process.script_path()?

let help = run.capture --text $exe --help
assert (help.status.exit_code() ?? -99) == 0, "xsh --help exits 0"
assert help.stdout.find("--startup") != null, "xsh --help lists documented options"
assert help.stdout.find("--deny") == null, "xsh --help has no deny option"
assert help.stdout.find("--no-sqlite") == null, "xsh --help has no no-sqlite option"
assert help.stdout.find("--sandbox") == null, "xsh --help has no sandbox option"
assert help.stdout.find("--disable-modules") == null, "xsh --help has no disable-modules option"

let denied = run.capture --text $exe --deny=sqlite $script
assert (denied.status.exit_code() ?? -99) == 2, "unknown deny option rejects with exit 2"
assert denied.stderr.find("unknown xsh option") != null, "deny option is unknown"

let true_status = run.status /bin/sh -c true
assert true_status.ok, "top-level script may spawn a subprocess"
let child = run.capture --text $exe -V
assert (child.status.exit_code() ?? -99) == 0, "subprocess stdout capture works"

let linux_probe = linux.set_no_new_privs()
if is_darwin {
  assert linux_probe is Err(_), "linux confinement primitive absent on macOS"
  if let Err(e) = linux_probe {
    let en = e.errno ?? -1
    assert en == 78, f"macOS linux primitive errno 78, got {en}"
  }
} else {
  assert linux_probe is Ok(_), "linux no_new_privs available on Linux"
}

print f"capability_probe: no runtime deny flag, subprocess allowed, static effects only ({sys})"
