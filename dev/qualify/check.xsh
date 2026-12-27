##! Negative-control check for the qualification gate. Builds synthetic
##! receipt sets under .work/tmp and proves dev/qualify/gate.xsh accepts a
##! complete passing set and rejects an incomplete or inconsistent one:
##! missing required cases or hosts, partial/unsupported/timeout/limited/
##! divergent/crashed/missing corpus or pack records, stale commits, the
##! unsafe durability profile, freeze blockers, records mismatch, failed
##! checks, failed replay counts, emulated hosts, summary mismatches and
##! missing summary rows.

use applet
use fs

const CLASSES = ["partial", "divergent", "unsupported", "limited", "timeout", "crashed", "missing"]
const HOSTS = ["macos-arm64", "linux-amd64", "linux-arm64"]

type Entry = {name: Str, value: Str}
type ReceiptSet = {macos: Map[Str], amd64: Map[Str], arm64: Map[Str]}
type GateRun = {ok: Bool, output: Str}

proc has_text(haystack: Str, needle: Str) -> Bool {
  haystack.split(separator: needle).len() > 1
}

proc require_ok(ok: Bool, message: Str) {
  if !ok { fail f"qualify-check: {message}" }
}

proc pack_names() -> List[Str] {
  let entries = fs.walk(p"tests/packs", gitignore: false, hidden: true)?.collect()
  var names: List[Str] = []
  for entry in entries {
    if entry.kind == "file" and entry.name.ends_with(".test") {
      names += [entry.name.byte_slice(0, entry.name.byte_len() - 5)]
    }
  }
  names
}

proc base_fields(host: Str, commit: Str, packs: List[Str]) -> Map[Str] {
  var f: Map[Str] = {}
  f["schema"] = "qualification-receipt/1"
  f["commit"] = commit
  f["host"] = host
  if host == "macos-arm64" {
    f["platform"] = "darwin/arm64"
    f["arch"] = "arm64"
    f["libc"] = "libSystem"
    f["kernel"] = "27.3.0"
    f["distribution"] = "macOS 27.3"
    f["image"] = "-"
  } else if host == "linux-amd64" {
    f["platform"] = "linux/amd64"
    f["arch"] = "x86_64"
    f["libc"] = "musl libc (x86_64) Version 1.2.5"
    f["kernel"] = "6.18.60-instabox"
    f["distribution"] = "Alpine 3.20.10"
    f["image"] = "alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc"
  } else {
    f["platform"] = "linux/arm64"
    f["arch"] = "aarch64"
    f["libc"] = "musl libc (aarch64) Version 1.2.5"
    f["kernel"] = "7.3.7"
    f["distribution"] = "Alpine 3.20.10"
    f["image"] = "alpine@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc"
  }
  f["emulated"] = "no"
  f["xsh_sha256"] = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  f["xsht_sha256"] = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  f["xsh_version"] = "xsh 0.0.1 (synthetic)"
  f["xsht_version"] = "xsht 0.0.1 (synthetic)"
  f["compiler"] = "cc synthetic"
  f["cap_ms"] = "900000"
  f["corpus_scope"] = "full"
  f["corpus_limit"] = "-"
  f["durability_profile"] = "durable"
  f["excluded_profiles"] = "unsafe"
  f["crash_profile"] = "durable"
  f["wal_profile"] = "durable"
  for key in [
    "check_check",
    "check_pure",
    "check_controls",
    "check_interop",
    "check_differential",
    "check_conformance",
    "check_corpus",
    "check_packs",
    "check_crash_campaign",
    "check_wal_campaign",
    "check_replays",
    "check_freeze",
  ] {
    f[key] = "pass 1 s"
  }
  f["corpus_files"] = "622"
  f["corpus_pass"] = "621"
  for name in CLASSES {
    f["corpus_" + name] = "0"
  }
  f["corpus_zero_record"] = "1"
  f["corpus_zero_record_id"] = "slt:index/view/10/slt_good_0"
  f["corpus_zero_record_sha256"] = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  f["corpus_zero_record_verified"] = "yes"
  f["corpus_records_passed"] = "5939879"
  f["corpus_records_total"] = "5939879"
  f["packs_total"] = "22"
  f["packs_pass"] = "22"
  for name in CLASSES {
    f["packs_" + name] = "0"
  }
  f["packs_records_passed"] = "3456"
  f["packs_records_total"] = "3456"
  for name in packs {
    f["pack_" + name] = "pass 100/100"
  }
  f["freeze_cases"] = "622"
  f["freeze_required_cases"] = "618"
  f["freeze_features"] = "392"
  f["freeze_packs"] = "22"
  f["freeze_covered"] = "255"
  f["freeze_blockers"] = "0"
  f["crash_seeds"] = "6"
  f["crash_trials"] = "6"
  f["crash_comparisons"] = "1000"
  f["crash_negative_controls"] = "1"
  f["wal_seeds"] = "4"
  f["wal_trials"] = "24"
  f["wal_commit_trials"] = "4"
  f["wal_checkpoint_trials"] = "16"
  f["wal_recovery_trials"] = "4"
  f["wal_comparisons"] = "1000"
  f["wal_negative_controls"] = "2"
  f["replays_scripts"] = "4"
  f["replays_pass"] = "4"
  f["replays_divergent"] = "0"
  f["replays_unsupported"] = "0"
  f["replays_crashed"] = "0"
  f["replays_missing"] = "0"
  f["replays_comparisons"] = "280"
  f["result"] = "pass"
  f
}

proc with_changes(fields: Map[Str], changes: List[Entry], remove_key: Str) -> Map[Str] {
  var out: Map[Str] = {}
  for {key, value} in fields {
    if remove_key != "" and key == remove_key { continue }
    out[key] = value
  }
  for change in changes {
    out[change.name] = change.value
  }
  out
}

proc render_receipt(fields: Map[Str]) -> Str {
  var lines: List[Str] = []
  for {key, value} in fields {
    lines += [f"{key}\t{value}"]
  }
  f"{lines.join("\n")}\n"
}

proc base_set(commit: Str, packs: List[Str]) -> ReceiptSet {
  ReceiptSet(
    macos: base_fields("macos-arm64", commit, packs),
    amd64: base_fields("linux-amd64", commit, packs),
    arm64: base_fields("linux-arm64", commit, packs),
  )
}

proc status_of(fields: Map[Str], key: Str) -> Str {
  let raw = fields.get(key) ?? ""
  let words = raw.trim().split(separator: " ")
  if words.len() == 0 { return "missing" }
  words[0]
}

proc check_ok(fields: Map[Str], key: Str) -> Bool {
  status_of(fields, key) == "pass"
}

proc summary_row(host: Str, f: Map[Str]) -> Str {
  let commit = f.get("commit") ?? ""
  let result = f.get("result") ?? ""
  let corpus_pass = f.get("corpus_pass") ?? ""
  let corpus_zero = f.get("corpus_zero_record") ?? "0"
  let corpus_accepted = (corpus_pass.trim().parse_int() ?? 0) + (corpus_zero.trim().parse_int() ?? 0)
  let corpus_files = f.get("corpus_files") ?? ""
  let records_passed = f.get("corpus_records_passed") ?? ""
  let records_total = f.get("corpus_records_total") ?? ""
  let packs_pass = f.get("packs_pass") ?? ""
  let packs_total = f.get("packs_total") ?? ""
  let campaigns = if check_ok(f, "check_crash_campaign") and check_ok(f, "check_wal_campaign") { "pass" } else { "fail" }
  let replays = if check_ok(f, "check_replays") { "pass" } else { "fail" }
  let freeze = if check_ok(f, "check_freeze") { "pass" } else { "fail" }
  f"{host}\t{commit}\t{result}\t{corpus_accepted}/{corpus_files}\t{records_passed}/{records_total}\t{packs_pass}/{packs_total}\t{campaigns}\t{replays}\t{freeze}\tsynthetic zero_record={corpus_zero}"
}

proc write_receipts(dir: Path, set: ReceiptSet) {
  let receipts = dir / "receipts"
  let _ = receipts.mkdir()
  (receipts / "macos-arm64.tsv").write_atomic(render_receipt(set.macos))?
  (receipts / "linux-amd64.tsv").write_atomic(render_receipt(set.amd64))?
  (receipts / "linux-arm64.tsv").write_atomic(render_receipt(set.arm64))?
}

proc write_summary(path: Path, set: ReceiptSet, skip_host: Str) {
  var lines: List[Str] = ["# host\tcommit\tresult\tcorpus_files\tcorpus_records\tpacks\tcampaigns\treplays\tfreeze\tnote"]
  if skip_host != "macos-arm64" { lines += [summary_row("macos-arm64", set.macos)] }
  if skip_host != "linux-amd64" { lines += [summary_row("linux-amd64", set.amd64)] }
  if skip_host != "linux-arm64" { lines += [summary_row("linux-arm64", set.arm64)] }
  path.write_atomic(f"{lines.join("\n")}\n")?
}

proc run_gate(dir: Path, commit: Str) -> GateRun {
  let exe = applet.current_exe()?
  let argv = [
    exe.display(),
    "dev/qualify/gate.xsh",
    "--receipts",
    (dir / "receipts").display(),
    "--summary",
    (dir / "qualification.tsv").display(),
    "--commit",
    commit,
  ]
  let out = run.capture --text @argv
  GateRun(ok: out.status.ok, output: f"{out.stdout}{out.stderr}")
}

proc expect_reject(label: Str, outcome: GateRun, token: Str) {
  require_ok(!outcome.ok, f"{label} was accepted by the gate")
  require_ok(has_text(outcome.output, token), f"{label} rejection did not mention [{token}]: {outcome.output}")
}

proc main() {
  let commit = run.text git rev-parse HEAD
  let commit_trim = commit.trim()
  let packs = pack_names()
  require_ok(packs.len() == 22, f"expected 22 pack files, found {packs.len()}")
  let base = base_set(commit_trim, packs)
  let scratch = p".work/tmp"
  let _ = scratch.mkdir()
  let root = fs.tempdir_in(scratch)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let summary = dir / "qualification.tsv"
  let target_pack = packs[0]
  let target_pack_key = "pack_" + target_pack
  var controls = 0

  write_receipts(dir, base)
  write_summary(summary, base, "")
  let clean = run_gate(dir, commit_trim)
  require_ok(clean.ok, f"complete synthetic receipt set was rejected: {clean.output}")
  require_ok(has_text(clean.output, "OPEN"), f"complete synthetic set did not report OPEN: {clean.output}")
  controls += 1

  let missing_case = ReceiptSet(
    macos: with_changes(base.macos, [], "check_interop"),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, missing_case)
  write_summary(summary, missing_case, "")
  expect_reject("missing required case", run_gate(dir, commit_trim), "check_interop")
  controls += 1

  write_receipts(dir, base)
  let _ = (dir / "receipts" / "linux-amd64.tsv").remove()
  write_summary(summary, base, "linux-amd64")
  expect_reject("missing host", run_gate(dir, commit_trim), "linux-amd64")
  controls += 1

  let stale_commit = "0000000000000000000000000000000000000000"
  let stale = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "commit", value: stale_commit)], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, stale)
  write_summary(summary, stale, "")
  expect_reject("stale commit", run_gate(dir, commit_trim), "stale commit")
  controls += 1

  let unsafe = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "durability_profile", value: "unsafe")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, unsafe)
  write_summary(summary, unsafe, "")
  expect_reject("unsafe durability profile", run_gate(dir, commit_trim), "durability profile unsafe")
  controls += 1

  let no_profile = ReceiptSet(
    macos: with_changes(base.macos, [], "durability_profile"),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, no_profile)
  write_summary(summary, no_profile, "")
  expect_reject("missing durability profile", run_gate(dir, commit_trim), "missing durability_profile")
  controls += 1

  for cls in CLASSES {
    let changed = ReceiptSet(
      macos: with_changes(base.macos, [Entry(name: "corpus_" + cls, value: "1")], ""),
      amd64: base.amd64,
      arm64: base.arm64,
    )
    write_receipts(dir, changed)
    write_summary(summary, changed, "")
    expect_reject(f"corpus {cls}", run_gate(dir, commit_trim), f"corpus {cls}")
    controls += 1
  }

  let zero_missing = ReceiptSet(
    macos: with_changes(base.macos, [], "corpus_zero_record"),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, zero_missing)
  write_summary(summary, zero_missing, "")
  expect_reject("zero-record count missing", run_gate(dir, commit_trim), "corpus_zero_record")
  controls += 1

  let zero_two = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_pass", value: "620"), Entry(name: "corpus_zero_record", value: "2")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, zero_two)
  write_summary(summary, zero_two, "")
  expect_reject("zero-record count two", run_gate(dir, commit_trim), "zero-record exception count")
  controls += 1

  let zero_none = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_pass", value: "622"), Entry(name: "corpus_zero_record", value: "0")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, zero_none)
  write_summary(summary, zero_none, "")
  expect_reject("zero-record count zero", run_gate(dir, commit_trim), "zero-record exception count")
  controls += 1

  let zero_id = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_zero_record_id", value: "slt:other/file")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, zero_id)
  write_summary(summary, zero_id, "")
  expect_reject("zero-record wrong id", run_gate(dir, commit_trim), "zero-record exception must name")
  controls += 1

  let zero_sha = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_zero_record_sha256", value: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, zero_sha)
  write_summary(summary, zero_sha, "")
  expect_reject("zero-record wrong sha", run_gate(dir, commit_trim), "zero-record exception sha256")
  controls += 1

  let zero_unverified = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_zero_record_verified", value: "no")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, zero_unverified)
  write_summary(summary, zero_unverified, "")
  expect_reject("zero-record unverified", run_gate(dir, commit_trim), "not verified")
  controls += 1

  let other_unexecuted = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_pass", value: "620"), Entry(name: "corpus_unsupported", value: "1")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, other_unexecuted)
  write_summary(summary, other_unexecuted, "")
  expect_reject("other unexecuted file", run_gate(dir, commit_trim), "corpus unsupported files 1")
  controls += 1

  for cls in CLASSES {
    let changed = ReceiptSet(
      macos: with_changes(base.macos, [Entry(name: target_pack_key, value: f"{cls} 99/100")], ""),
      amd64: base.amd64,
      arm64: base.arm64,
    )
    write_receipts(dir, changed)
    write_summary(summary, changed, "")
    expect_reject(f"pack {cls}", run_gate(dir, commit_trim), f"pack {target_pack} is {cls}")
    controls += 1
  }

  let missing_pack = ReceiptSet(
    macos: with_changes(base.macos, [], target_pack_key),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, missing_pack)
  write_summary(summary, missing_pack, "")
  expect_reject("missing pack row", run_gate(dir, commit_trim), f"missing pack row pack_{target_pack}")
  controls += 1

  let covered = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "freeze_covered", value: "254")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, covered)
  write_summary(summary, covered, "")
  expect_reject("freeze coverage", run_gate(dir, commit_trim), "freeze covered")
  controls += 1

  let blockers = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "freeze_blockers", value: "1")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, blockers)
  write_summary(summary, blockers, "")
  expect_reject("freeze blockers", run_gate(dir, commit_trim), "freeze blockers")
  controls += 1

  let records = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "corpus_records_passed", value: "5939878")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, records)
  write_summary(summary, records, "")
  expect_reject("corpus records mismatch", run_gate(dir, commit_trim), "corpus records passed")
  controls += 1

  let failed_check = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "check_controls", value: "fail 1 s")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, failed_check)
  write_summary(summary, failed_check, "")
  expect_reject("failed check", run_gate(dir, commit_trim), "check_controls")
  controls += 1

  let replays = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "replays_unsupported", value: "1")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, replays)
  write_summary(summary, replays, "")
  expect_reject("replay unsupported", run_gate(dir, commit_trim), "replay unsupported")
  controls += 1

  let emulated = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "emulated", value: "yes")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, emulated)
  write_summary(summary, emulated, "")
  expect_reject("emulated host", run_gate(dir, commit_trim), "emulated")
  controls += 1

  let campaign = ReceiptSet(
    macos: with_changes(base.macos, [Entry(name: "crash_negative_controls", value: "0")], ""),
    amd64: base.amd64,
    arm64: base.arm64,
  )
  write_receipts(dir, campaign)
  write_summary(summary, campaign, "")
  expect_reject("campaign count", run_gate(dir, commit_trim), "crash_negative_controls")
  controls += 1

  write_receipts(dir, base)
  write_summary(summary, base, "")
  let summary_text = summary.read_text()?
  summary.write_atomic(summary_text.replace("622/622", with: "621/622"))?
  expect_reject("summary mismatch", run_gate(dir, commit_trim), "summary")
  controls += 1

  write_receipts(dir, base)
  write_summary(summary, base, "linux-arm64")
  expect_reject("summary missing row", run_gate(dir, commit_trim), "missing row for host linux-arm64")
  controls += 1

  write_receipts(dir, base)
  write_summary(summary, base, "")
  let _ = summary.remove()
  expect_reject("missing summary", run_gate(dir, commit_trim), "missing qualification summary")
  controls += 1

  print f"qualify-check: {controls} controls passed; complete synthetic receipt set accepted, every incomplete case rejected"
}
