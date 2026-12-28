##! C6 qualification gate. Reads conformance/receipts/<host>.tsv and
##! conformance/qualification.tsv and exits 0 only when every required host
##! (macos-arm64, linux-amd64, linux-arm64) has a fresh passing receipt for the
##! exact commit with durable profiles, full-corpus and pack accounting with
##! fixed denominators, passing crash and WAL campaigns, strict replays and
##! freeze coverage, and the summary agrees with the receipts. Otherwise
##! prints every unmet requirement and exits 1.

use fs

const SCHEMA = "qualification-receipt/2"
const FILE_KEY_SCHEMA = "qualification-file-key/1"
const FILE_ROW_SCHEMA = "qualification-file-receipt/1"
const CORPUS_REVISION = "c93ac416f05635ff5cc490009add936d9753d01d"
const FILE_ROW_COLUMNS = 26
const HOSTS = ["macos-arm64", "linux-amd64", "linux-arm64"]
const REQUIRED_CHECKS = [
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
]
const CORPUS_FILES = 622
const FROZEN_ZERO_RECORD_ID = "slt:index/view/10/slt_good_0"
const FROZEN_ZERO_RECORD_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
const PACKS_TOTAL = 22
const SCOPE_COVERED = 255
const SCOPE_BLOCKERS = 0
const CLASSES = ["partial", "divergent", "unsupported", "limited", "timeout", "crashed", "missing"]
const CORPUS_COUNT_FIELDS = [
  "corpus_files",
  "corpus_pass",
  "corpus_partial",
  "corpus_divergent",
  "corpus_unsupported",
  "corpus_limited",
  "corpus_timeout",
  "corpus_crashed",
  "corpus_missing",
  "corpus_records_passed",
  "corpus_records_total",
  "corpus_zero_record",
]
const PACK_COUNT_FIELDS = [
  "packs_total",
  "packs_pass",
  "packs_partial",
  "packs_divergent",
  "packs_unsupported",
  "packs_limited",
  "packs_timeout",
  "packs_crashed",
  "packs_missing",
  "packs_records_passed",
  "packs_records_total",
]
const METADATA_FIELDS = [
  "platform",
  "arch",
  "libc",
  "kernel",
  "distribution",
  "image",
  "xsh_version",
  "xsht_version",
  "compiler",
]
const SUMMARY_HEADER = "# host\tcommit\tresult\tcorpus_files\tcorpus_records\tpacks\tcampaigns\treplays\tfreeze\tnote"

type CaseRow = {
  path: Str,
  sha: Str,
  unit: Str,
  capability: Str,
  disposition: Str,
}

pure is_digit(byte: Int) -> Bool {
  byte >= 48 and byte <= 57
}

pure is_hex_digit(byte: Int) -> Bool {
  (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)
}

proc is_sha256(text: Str) -> Bool {
  if text.byte_len() != 64 { return false }
  for index in range(64) {
    if !is_hex_digit(text.byte_at(index) ?? -1) { return false }
  }
  true
}

proc parse_int_strict(text: Str) -> Int {
  let trimmed = text.trim()
  if trimmed.byte_len() == 0 { return -1 }
  for index in range(trimmed.byte_len()) {
    if !is_digit(trimmed.byte_at(index) ?? -1) { return -1 }
  }
  trimmed.parse_int() ?? -1
}

proc sha256_text(text: Str) -> Str {
  bytes.from_text(text).sha256().hex()
}

proc expected_target(platform: Str, arch: Str) -> Str {
  if platform == "darwin/arm64" and arch == "arm64" { return "aarch64-apple-darwin" }
  if platform == "linux/x86_64" or platform == "linux/amd64" { return "x86_64-linux-musl" }
  if platform == "linux/aarch64" or platform == "linux/arm64" { return "aarch64-linux-musl" }
  ""
}

proc toolchain_text(fields: Map[Str]) -> Str {
  let lines = [
    f"target={get_str(fields, "toolchain_target")}",
    f"xsh_sha256={get_str(fields, "xsh_sha256")}",
    f"xsht_sha256={get_str(fields, "xsht_sha256")}",
    f"xsh_pinned_sha256={get_str(fields, "toolchain_xsh_pinned_sha256")}",
    f"xsht_pinned_sha256={get_str(fields, "toolchain_xsht_pinned_sha256")}",
    f"adapter_stamp={get_str(fields, "toolchain_adapter_stamp")}",
    f"adapter_sha256={get_str(fields, "toolchain_adapter_sha256")}",
    f"oracle_source_sha256={get_str(fields, "toolchain_oracle_source_sha256")}",
    f"oracle_sqlite_source_id={get_str(fields, "toolchain_oracle_sqlite_source_id")}",
    f"image={get_str(fields, "image")}",
  ]
  f"{lines.join("\n")}\n"
}

proc exec_text(fields: Map[Str]) -> Str {
  let cap_ms = get_str(fields, "cap_ms").trim()
  let lines = [
    f"driver={get_str(fields, "driver")}",
    f"driver_flags={get_str(fields, "driver_flags")}",
    f"cap_ms={cap_ms}",
    f"file_timeout_ms={cap_ms}",
    f"file_timeout_scope={get_str(fields, "file_timeout_scope")}",
    f"corpus_shards={get_str(fields, "corpus_shards").trim()}",
    f"pack_jobs={get_str(fields, "pack_jobs").trim()}",
  ]
  f"{lines.join("\n")}\n"
}

proc key_text(fields: Map[Str]) -> Str {
  let lines = [
    f"engine_revision={get_str(fields, "commit")}",
    f"toolchain_digest={get_str(fields, "toolchain_digest")}",
    f"corpus_revision={get_str(fields, "corpus_revision")}",
    f"corpus_cases_sha256={get_str(fields, "corpus_cases_sha256")}",
    f"corpus_manifest_sha256={get_str(fields, "corpus_manifest_sha256")}",
    f"host={get_str(fields, "host")}",
    f"platform={get_str(fields, "platform")}",
    f"arch={get_str(fields, "arch")}",
    f"libc={get_str(fields, "libc")}",
    f"kernel={get_str(fields, "kernel")}",
    f"distribution={get_str(fields, "distribution")}",
    f"emulated={get_str(fields, "emulated")}",
    f"exec_config_digest={get_str(fields, "exec_config_digest")}",
  ]
  f"{lines.join("\n")}\n"
}

proc parse_fields(text: Str) -> Map[Str] {
  var fields: Map[Str] = {}
  for line in text.split(separator: "\n") {
    if line == "" or line.starts_with("#") { continue }
    let parts = line.split(separator: "\t")
    if parts.len() >= 2 {
      fields[parts[0]] = parts[1]
    }
  }
  fields
}

proc get_str(fields: Map[Str], key: Str) -> Str {
  fields.get(key) ?? ""
}

proc get_int(fields: Map[Str], key: Str) -> Int {
  get_str(fields, key).trim().parse_int() ?? -1
}

proc has_field(fields: Map[Str], key: Str) -> Bool {
  key in fields
}

proc check_status(fields: Map[Str], key: Str) -> Str {
  if !has_field(fields, key) { return "missing" }
  let words = get_str(fields, key).trim().split(separator: " ")
  if words.len() == 0 { return "empty" }
  words[0]
}

proc check_ok(fields: Map[Str], key: Str) -> Bool {
  check_status(fields, key) == "pass"
}

proc pass_fail(ok: Bool) -> Str {
  if ok { "pass" } else { "fail" }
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

proc evaluate_receipt(host: Str, commit: Str, receipts_dir: Path, packs: List[Str], cases_sha: Str, manifest_sha: Str) -> List[Str] {
  var out: List[Str] = []
  let path = receipts_dir / (host + ".tsv")
  if !(path.exists() ?? false) {
    out += [f"host {host}: missing receipt {path.display()}"]
    return out
  }
  let text = match path.read_text() {
    Ok(value) => value,
    Err(error) => {
      out += [f"host {host}: cannot read receipt: {error.message}"]
      return out
    },
  }
  let fields = parse_fields(text)
  if !has_field(fields, "schema") or get_str(fields, "schema") != SCHEMA {
    out += [f"host {host}: missing or unknown receipt schema (need {SCHEMA})"]
  }
  if !has_field(fields, "host") or get_str(fields, "host") != host {
    out += [f"host {host}: receipt host field does not name {host}"]
  }
  if !has_field(fields, "commit") {
    out += [f"host {host}: missing commit"]
  } else if get_str(fields, "commit") != commit {
    out += [f"host {host}: stale commit receipt {get_str(fields, "commit")} (expected {commit})"]
  }
  for key in METADATA_FIELDS {
    if !has_field(fields, key) or get_str(fields, key) == "" {
      out += [f"host {host}: missing metadata {key}"]
    }
  }
  if !has_field(fields, "emulated") {
    out += [f"host {host}: missing emulated flag"]
  } else if get_str(fields, "emulated") != "no" {
    out += [f"host {host}: emulated host is not a qualification host (emulated={get_str(fields, "emulated")})"]
  }
  for key in ["xsh_sha256", "xsht_sha256"] {
    if !has_field(fields, key) {
      out += [f"host {host}: missing tool digest {key}"]
    } else if !is_sha256(get_str(fields, key).trim()) {
      out += [f"host {host}: invalid tool digest {key}"]
    }
  }
  if !has_field(fields, "corpus_revision") or get_str(fields, "corpus_revision") == "" {
    out += [f"host {host}: missing corpus revision"]
  } else if get_str(fields, "corpus_revision") != CORPUS_REVISION {
    out += [f"host {host}: corpus revision {get_str(fields, "corpus_revision")} does not match pinned {CORPUS_REVISION}"]
  }
  for key in ["corpus_cases_sha256", "corpus_manifest_sha256"] {
    if !has_field(fields, key) or get_str(fields, key) == "" {
      out += [f"host {host}: missing {key}"]
    } else if !is_sha256(get_str(fields, key).trim()) {
      out += [f"host {host}: invalid {key}"]
    }
  }
  if has_field(fields, "corpus_cases_sha256") and get_str(fields, "corpus_cases_sha256") != cases_sha {
    out += [f"host {host}: corpus cases digest {get_str(fields, "corpus_cases_sha256")} does not match conformance/cases.tsv {cases_sha}"]
  }
  if has_field(fields, "corpus_manifest_sha256") and get_str(fields, "corpus_manifest_sha256") != manifest_sha {
    out += [f"host {host}: corpus manifest digest {get_str(fields, "corpus_manifest_sha256")} does not match dev/qualify/full-manifest.tsv {manifest_sha}"]
  }
  for key in ["toolchain_target", "toolchain_xsh_pinned_sha256", "toolchain_xsht_pinned_sha256", "toolchain_adapter_stamp", "toolchain_adapter_sha256", "toolchain_oracle_source_sha256", "toolchain_oracle_sqlite_source_id", "toolchain_digest"] {
    if !has_field(fields, key) or get_str(fields, key).trim() == "" {
      out += [f"host {host}: missing toolchain field {key}"]
    }
  }
  for key in ["toolchain_xsh_pinned_sha256", "toolchain_xsht_pinned_sha256", "toolchain_adapter_stamp", "toolchain_adapter_sha256", "toolchain_digest"] {
    if has_field(fields, key) and !is_sha256(get_str(fields, key).trim()) {
      out += [f"host {host}: invalid toolchain digest field {key}"]
    }
  }
  if has_field(fields, "toolchain_xsh_pinned_sha256") and get_str(fields, "xsh_sha256") != get_str(fields, "toolchain_xsh_pinned_sha256") {
    out += [f"host {host}: toolchain digest mismatch: xsh_sha256 {get_str(fields, "xsh_sha256")} != pinned {get_str(fields, "toolchain_xsh_pinned_sha256")}"]
  }
  if has_field(fields, "toolchain_xsht_pinned_sha256") and get_str(fields, "xsht_sha256") != get_str(fields, "toolchain_xsht_pinned_sha256") {
    out += [f"host {host}: toolchain digest mismatch: xsht_sha256 {get_str(fields, "xsht_sha256")} != pinned {get_str(fields, "toolchain_xsht_pinned_sha256")}"]
  }
  if has_field(fields, "toolchain_target") {
    let want_target = expected_target(get_str(fields, "platform"), get_str(fields, "arch"))
    if want_target == "" or get_str(fields, "toolchain_target") != want_target {
      out += [f"host {host}: toolchain target {get_str(fields, "toolchain_target")} does not match host {get_str(fields, "platform")} expected {want_target}"]
    }
  }
  if has_field(fields, "toolchain_digest") {
    let computed = sha256_text(toolchain_text(fields))
    if get_str(fields, "toolchain_digest") != computed {
      out += [f"host {host}: toolchain digest {get_str(fields, "toolchain_digest")} does not match toolchain components {computed}"]
    }
  }
  for key in ["pack_jobs", "driver", "driver_flags", "file_timeout_ms", "file_timeout_scope", "exec_config_digest", "key_digest"] {
    if !has_field(fields, key) or get_str(fields, key).trim() == "" {
      out += [f"host {host}: missing execution config field {key}"]
    }
  }
  if has_field(fields, "corpus_shards") and parse_int_strict(get_str(fields, "corpus_shards")) <= 0 {
    out += [f"host {host}: invalid corpus_shards {get_str(fields, "corpus_shards")}"]
  }
  if has_field(fields, "pack_jobs") and parse_int_strict(get_str(fields, "pack_jobs")) <= 0 {
    out += [f"host {host}: invalid pack_jobs {get_str(fields, "pack_jobs")}"]
  }
  if has_field(fields, "driver") and get_str(fields, "driver") != "native" {
    out += [f"host {host}: execution config driver {get_str(fields, "driver")} is not native"]
  }
  if has_field(fields, "driver_flags") and get_str(fields, "driver_flags") != "--memory" {
    out += [f"host {host}: execution config driver_flags {get_str(fields, "driver_flags")} is not --memory"]
  }
  if has_field(fields, "file_timeout_scope") and get_str(fields, "file_timeout_scope") != "per-file" {
    out += [f"host {host}: execution config file_timeout_scope {get_str(fields, "file_timeout_scope")} is not per-file"]
  }
  if has_field(fields, "file_timeout_ms") and get_str(fields, "file_timeout_ms").trim() != get_str(fields, "cap_ms").trim() {
    out += [f"host {host}: execution config file_timeout_ms {get_str(fields, "file_timeout_ms")} != cap_ms {get_str(fields, "cap_ms")}"]
  }
  if has_field(fields, "exec_config_digest") {
    if !is_sha256(get_str(fields, "exec_config_digest").trim()) {
      out += [f"host {host}: invalid execution config digest"]
    } else {
      let computed = sha256_text(exec_text(fields))
      if get_str(fields, "exec_config_digest") != computed {
        out += [f"host {host}: execution config digest {get_str(fields, "exec_config_digest")} does not match execution config components {computed}"]
      }
    }
  }
  if has_field(fields, "key_digest") {
    if !is_sha256(get_str(fields, "key_digest").trim()) {
      out += [f"host {host}: invalid key_digest"]
    } else {
      let computed = sha256_text(key_text(fields))
      if get_str(fields, "key_digest") != computed {
        out += [f"host {host}: key_digest {get_str(fields, "key_digest")} does not match receipt identity {computed}"]
      }
    }
  }
  if !has_field(fields, "file_receipts") {
    out += [f"host {host}: missing file_receipts count"]
  } else if parse_int_strict(get_str(fields, "file_receipts")) != CORPUS_FILES {
    out += [f"host {host}: file receipts count {get_str(fields, "file_receipts")} != fixed denominator {CORPUS_FILES}"]
  }
  if !has_field(fields, "cap_ms") {
    out += [f"host {host}: missing cap_ms"]
  } else if get_int(fields, "cap_ms") <= 0 {
    out += [f"host {host}: invalid cap_ms {get_str(fields, "cap_ms")}"]
  }
  if !has_field(fields, "corpus_scope") {
    out += [f"host {host}: missing corpus_scope"]
  } else if get_str(fields, "corpus_scope") != "full" {
    out += [f"host {host}: corpus scope {get_str(fields, "corpus_scope")} is not the full {CORPUS_FILES}-file corpus"]
  }
  if !has_field(fields, "durability_profile") {
    out += [f"host {host}: missing durability_profile (durable required)"]
  } else if get_str(fields, "durability_profile") != "durable" {
    out += [f"host {host}: durability profile {get_str(fields, "durability_profile")} is not durable (unsafe profile excluded)"]
  }
  if !has_field(fields, "excluded_profiles") {
    out += [f"host {host}: missing excluded_profiles (unsafe must be recorded)"]
  } else if !("unsafe" in get_str(fields, "excluded_profiles").split(separator: ",")) {
    out += [f"host {host}: excluded_profiles must record unsafe"]
  }
  for key in ["crash_profile", "wal_profile"] {
    if !has_field(fields, key) {
      out += [f"host {host}: missing {key} (durable required)"]
    } else if get_str(fields, key) != "durable" {
      out += [f"host {host}: {key} {get_str(fields, key)} is not durable"]
    }
  }
  if !has_field(fields, "result") {
    out += [f"host {host}: missing result"]
  } else if get_str(fields, "result") != "pass" {
    out += [f"host {host}: result is {get_str(fields, "result")}"]
  }
  for key in REQUIRED_CHECKS {
    if !has_field(fields, key) {
      out += [f"host {host}: missing required case {key}"]
      continue
    }
    let status = check_status(fields, key)
    if status != "pass" {
      out += [f"host {host}: required case {key} did not pass ({get_str(fields, key)})"]
    }
  }
  var corpus_fields_present = true
  for key in CORPUS_COUNT_FIELDS {
    if !has_field(fields, key) {
      out += [f"host {host}: missing corpus count {key}"]
      corpus_fields_present = false
    }
  }
  if corpus_fields_present {
    let files = get_int(fields, "corpus_files")
    let passed = get_int(fields, "corpus_pass")
    let zero_record = get_int(fields, "corpus_zero_record")
    if files != CORPUS_FILES {
      out += [f"host {host}: corpus files total {files} != fixed denominator {CORPUS_FILES}"]
    }
    if get_str(fields, "corpus_zero_record_id") != FROZEN_ZERO_RECORD_ID {
      out += [f"host {host}: corpus zero-record exception must name the frozen file {FROZEN_ZERO_RECORD_ID} (got {get_str(fields, "corpus_zero_record_id")})"]
    }
    if get_str(fields, "corpus_zero_record_sha256") != FROZEN_ZERO_RECORD_SHA256 {
      out += [f"host {host}: corpus zero-record exception sha256 does not match the empty pinned file"]
    }
    if get_str(fields, "corpus_zero_record_verified") != "yes" {
      out += [f"host {host}: corpus zero-record exception is not verified against the pinned corpus"]
    }
    if zero_record != 1 {
      out += [f"host {host}: corpus zero-record exception count {zero_record} != 1"]
    }
    if passed + zero_record != CORPUS_FILES {
      out += [f"host {host}: corpus pass files {passed} plus verified zero-record exception {zero_record} != {CORPUS_FILES}"]
    }
    var sum = passed + zero_record
    for name in CLASSES {
      let value = get_int(fields, "corpus_" + name)
      if value != 0 {
        out += [f"host {host}: corpus {name} files {value} must be 0"]
      }
      sum += value
    }
    if sum != files {
      out += [f"host {host}: corpus class counts sum {sum} != files {files}"]
    }
    let records_passed = get_int(fields, "corpus_records_passed")
    let records_total = get_int(fields, "corpus_records_total")
    if records_total <= 0 {
      out += [f"host {host}: corpus records total {records_total} must be positive"]
    }
    if records_passed != records_total {
      out += [f"host {host}: corpus records passed {records_passed} != total {records_total}"]
    }
  }
  var pack_fields_present = true
  for key in PACK_COUNT_FIELDS {
    if !has_field(fields, key) {
      out += [f"host {host}: missing pack count {key}"]
      pack_fields_present = false
    }
  }
  if pack_fields_present {
    let total = get_int(fields, "packs_total")
    let passed = get_int(fields, "packs_pass")
    if total != PACKS_TOTAL {
      out += [f"host {host}: packs total {total} != fixed denominator {PACKS_TOTAL}"]
    }
    if passed != PACKS_TOTAL {
      out += [f"host {host}: packs pass {passed} != {PACKS_TOTAL}"]
    }
    var sum = passed
    for name in CLASSES {
      let value = get_int(fields, "packs_" + name)
      if value != 0 {
        out += [f"host {host}: packs {name} {value} must be 0"]
      }
      sum += value
    }
    if sum != total {
      out += [f"host {host}: pack class counts sum {sum} != total {total}"]
    }
    let records_passed = get_int(fields, "packs_records_passed")
    let records_total = get_int(fields, "packs_records_total")
    if records_total <= 0 {
      out += [f"host {host}: packs records total {records_total} must be positive"]
    }
    if records_passed != records_total {
      out += [f"host {host}: packs records passed {records_passed} != total {records_total}"]
    }
  }
  if packs.len() != PACKS_TOTAL {
    out += [f"repository tests/packs has {packs.len()} packs, expected {PACKS_TOTAL}"]
  }
  for name in packs {
    let key = "pack_" + name
    if !has_field(fields, key) {
      out += [f"host {host}: missing pack row pack_{name}"]
      continue
    }
    let raw = get_str(fields, key).trim()
    let words = raw.split(separator: " ")
    if words.len() != 2 {
      out += [f"host {host}: malformed pack row pack_{name}: {raw}"]
      continue
    }
    let class_name = words[0]
    let counts = words[1].split(separator: "/")
    if counts.len() != 2 {
      out += [f"host {host}: malformed pack counts for {name}: {raw}"]
      continue
    }
    let passed = counts[0].trim().parse_int() ?? -1
    let total = counts[1].trim().parse_int() ?? -1
    if class_name != "pass" {
      out += [f"host {host}: pack {name} is {class_name} {counts[0]}/{counts[1]} (whole pass required)"]
    }
    if total <= 0 or passed != total or passed < 0 {
      out += [f"host {host}: pack {name} is not whole: {passed}/{total}"]
    }
  }
  if !has_field(fields, "freeze_covered") {
    out += [f"host {host}: missing freeze_covered"]
  } else if get_int(fields, "freeze_covered") != SCOPE_COVERED {
    out += [f"host {host}: freeze covered {get_str(fields, "freeze_covered")} != {SCOPE_COVERED}"]
  }
  if !has_field(fields, "freeze_blockers") {
    out += [f"host {host}: missing freeze_blockers"]
  } else if get_int(fields, "freeze_blockers") != SCOPE_BLOCKERS {
    out += [f"host {host}: freeze blockers {get_str(fields, "freeze_blockers")} != {SCOPE_BLOCKERS}"]
  }
  if !has_field(fields, "freeze_cases") {
    out += [f"host {host}: missing freeze_cases"]
  } else if get_int(fields, "freeze_cases") != CORPUS_FILES {
    out += [f"host {host}: freeze cases {get_str(fields, "freeze_cases")} != {CORPUS_FILES}"]
  }
  if !has_field(fields, "freeze_packs") {
    out += [f"host {host}: missing freeze_packs"]
  } else if get_int(fields, "freeze_packs") != PACKS_TOTAL {
    out += [f"host {host}: freeze packs {get_str(fields, "freeze_packs")} != {PACKS_TOTAL}"]
  }
  let crash_fields = ["crash_seeds", "crash_trials", "crash_comparisons", "crash_negative_controls"]
  for key in crash_fields {
    if !has_field(fields, key) {
      out += [f"host {host}: missing campaign count {key}"]
    } else if get_int(fields, key) <= 0 {
      out += [f"host {host}: campaign count {key} {get_str(fields, key)} must be positive"]
    }
  }
  let wal_fields = [
    "wal_seeds",
    "wal_trials",
    "wal_commit_trials",
    "wal_checkpoint_trials",
    "wal_recovery_trials",
    "wal_comparisons",
    "wal_negative_controls",
  ]
  for key in wal_fields {
    if !has_field(fields, key) {
      out += [f"host {host}: missing WAL campaign count {key}"]
    } else if get_int(fields, key) <= 0 {
      out += [f"host {host}: WAL campaign count {key} {get_str(fields, key)} must be positive"]
    }
  }
  let replay_fields = [
    "replays_scripts",
    "replays_pass",
    "replays_divergent",
    "replays_unsupported",
    "replays_crashed",
    "replays_missing",
    "replays_comparisons",
  ]
  var replay_fields_present = true
  for key in replay_fields {
    if !has_field(fields, key) {
      out += [f"host {host}: missing replay count {key}"]
      replay_fields_present = false
    }
  }
  if replay_fields_present {
    let scripts = get_int(fields, "replays_scripts")
    let passed = get_int(fields, "replays_pass")
    if scripts <= 0 {
      out += [f"host {host}: replay scripts {scripts} must be positive"]
    }
    if passed != scripts {
      out += [f"host {host}: replay pass {passed} != scripts {scripts}"]
    }
    for name in ["divergent", "unsupported", "crashed", "missing"] {
      let value = get_int(fields, "replays_" + name)
      if value != 0 {
        out += [f"host {host}: replay {name} scripts {value} must be 0"]
      }
    }
    if get_int(fields, "replays_comparisons") <= 0 {
      out += [f"host {host}: replay comparisons must be positive"]
    }
  }
  out
}

proc empty_case() -> CaseRow {
  CaseRow(path: "", sha: "", unit: "", capability: "", disposition: "")
}

proc load_manifest() -> Map[Str] {
  var out: Map[Str] = {}
  let text = match fp"dev/qualify/full-manifest.tsv".read_text() {
    Ok(value) => value,
    Err(error) => {
      eprint f"gate: cannot read dev/qualify/full-manifest.tsv: {error.message}"
      exit 2
    },
  }
  for line in text.split(separator: "\n") {
    if line == "" or line.starts_with("#") { continue }
    let cols = line.split(separator: "\t")
    if cols.len() >= 2 { out[cols[0]] = cols[1] }
  }
  out
}

proc load_cases() -> Map[CaseRow] {
  var out: Map[CaseRow] = {}
  let text = match fp"conformance/cases.tsv".read_text() {
    Ok(value) => value,
    Err(error) => {
      eprint f"gate: cannot read conformance/cases.tsv: {error.message}"
      exit 2
    },
  }
  for line in text.split(separator: "\n") {
    if line == "" or line.starts_with("#") { continue }
    let cols = line.split(separator: "\t")
    if cols.len() >= 9 {
      out[cols[0]] = CaseRow(path: cols[2], sha: cols[3], unit: cols[6], capability: cols[7], disposition: cols[8])
    }
  }
  out
}

proc evaluate_file_receipts(host: Str, commit: Str, receipts_dir: Path, manifest: Map[Str], cases: Map[CaseRow]) -> List[Str] {
  var out: List[Str] = []
  let receipt_path = receipts_dir / (host + ".tsv")
  if !(receipt_path.exists() ?? false) { return out }
  let receipt_text = match receipt_path.read_text() {
    Ok(value) => value,
    Err(_) => { return out },
  }
  let receipt_fields = parse_fields(receipt_text)
  let dir = receipts_dir / host
  let key_path = dir / "key.tsv"
  if !(key_path.exists() ?? false) {
    out += [f"host {host}: missing file key {key_path.display()}"]
    return out
  }
  let key_fields = parse_fields(match key_path.read_text() {
    Ok(value) => value,
    Err(error) => { out += [f"host {host}: cannot read file key: {error.message}"]; return out },
  })
  if get_str(key_fields, "schema") != FILE_KEY_SCHEMA {
    out += [f"host {host}: missing or unknown file key schema (need {FILE_KEY_SCHEMA})"]
  }
  if get_str(key_fields, "file_receipt_schema") != FILE_ROW_SCHEMA {
    out += [f"host {host}: file receipt schema {get_str(key_fields, "file_receipt_schema")} does not name {FILE_ROW_SCHEMA}"]
  }
  let key_receipt_fields = [
    ["commit", "commit"],
    ["toolchain_digest", "toolchain_digest"],
    ["toolchain_target", "toolchain_target"],
    ["toolchain_xsh_sha256", "xsh_sha256"],
    ["toolchain_xsht_sha256", "xsht_sha256"],
    ["toolchain_xsh_pinned_sha256", "toolchain_xsh_pinned_sha256"],
    ["toolchain_xsht_pinned_sha256", "toolchain_xsht_pinned_sha256"],
    ["toolchain_adapter_stamp", "toolchain_adapter_stamp"],
    ["toolchain_adapter_sha256", "toolchain_adapter_sha256"],
    ["toolchain_oracle_source_sha256", "toolchain_oracle_source_sha256"],
    ["toolchain_oracle_sqlite_source_id", "toolchain_oracle_sqlite_source_id"],
    ["toolchain_image", "image"],
    ["corpus_revision", "corpus_revision"],
    ["corpus_cases_sha256", "corpus_cases_sha256"],
    ["corpus_manifest_sha256", "corpus_manifest_sha256"],
    ["host", "host"],
    ["host_platform", "platform"],
    ["host_arch", "arch"],
    ["host_libc", "libc"],
    ["host_kernel", "kernel"],
    ["host_distribution", "distribution"],
    ["host_emulated", "emulated"],
    ["exec_config_digest", "exec_config_digest"],
    ["exec_cap_ms", "cap_ms"],
    ["exec_corpus_shards", "corpus_shards"],
    ["exec_pack_jobs", "pack_jobs"],
    ["exec_driver", "driver"],
    ["exec_driver_flags", "driver_flags"],
    ["exec_file_timeout_ms", "file_timeout_ms"],
    ["exec_file_timeout_scope", "file_timeout_scope"],
    ["key_digest", "key_digest"],
  ]
  for pair in key_receipt_fields {
    let key_name = pair[0]
    let receipt_name = pair[1]
    let key_value = get_str(key_fields, key_name)
    let receipt_value = get_str(receipt_fields, receipt_name)
    if key_value == "" or receipt_value == "" {
      out += [f"host {host}: file key or receipt missing {key_name}"]
    } else if key_value != receipt_value {
      out += [f"host {host}: file key {key_name} {key_value} does not match receipt {receipt_name} {receipt_value}"]
    }
  }
  let files_dir = dir / "files"
  if !(files_dir.exists() ?? false) {
    out += [f"host {host}: missing file receipts directory {files_dir.display()}"]
    return out
  }
  let entries = fs.walk(files_dir, gitignore: false, hidden: true)?.collect()
  var seen: Map[Str] = {}
  var pass_count = 0
  var zero_count = 0
  var sum_passed = 0
  var sum_total = 0
  for entry in entries {
    if entry.kind != "file" or !entry.name.ends_with(".tsv") { continue }
    let text = match (files_dir / entry.name).read_text() {
      Ok(value) => value,
      Err(error) => {
        out += [f"host {host}: cannot read file receipt {entry.name}: {error.message}"]
        continue
      },
    }
    var lines: List[Str] = []
    for line in text.split(separator: "\n") {
      if line != "" { lines += [line] }
    }
    if lines.len() != 1 {
      out += [f"host {host}: corrupt file receipt {entry.name}: {lines.len()} rows"]
      continue
    }
    let cols = lines[0].split(separator: "\t")
    if cols.len() != FILE_ROW_COLUMNS {
      out += [f"host {host}: corrupt file receipt {entry.name}: {cols.len()} columns"]
      continue
    }
    let id = cols[0]
    if !(id in manifest) {
      out += [f"host {host}: unexpected file receipt id {id}"]
      continue
    }
    if id in seen {
      out += [f"host {host}: duplicate file receipt for {id}"]
      continue
    }
    seen[id] = "yes"
    let row_case = cases.get(id) ?? empty_case()
    if row_case.path == "" {
      out += [f"host {host}: file receipt {id} has no inventory row"]
      continue
    }
    let outcome = cols[5]
    let executed = parse_int_strict(cols[6])
    let skipped = parse_int_strict(cols[7])
    let passed = parse_int_strict(cols[8])
    let unsupported = parse_int_strict(cols[9])
    let divergent = parse_int_strict(cols[10])
    let limited = parse_int_strict(cols[11])
    let total = parse_int_strict(cols[13])
    let manifest_total = parse_int_strict(manifest.get(id) ?? "-1")
    if executed < 0 or skipped < 0 or passed < 0 or unsupported < 0 or divergent < 0 or limited < 0 or total < 0 {
      out += [f"host {host}: corrupt file receipt {id}: non-numeric counts"]
      continue
    }
    if total != manifest_total {
      out += [f"host {host}: file receipt {id} total {total} != manifest total {manifest_total}"]
    }
    if cols[1] != row_case.path {
      out += [f"host {host}: file receipt {id} path {cols[1]} does not match inventory {row_case.path}"]
    }
    if cols[2] != row_case.disposition {
      out += [f"host {host}: file receipt {id} disposition {cols[2]} does not match inventory {row_case.disposition}"]
    }
    if cols[3] != row_case.unit {
      out += [f"host {host}: file receipt {id} unit {cols[3]} does not match inventory {row_case.unit}"]
    }
    if cols[4] != row_case.capability {
      out += [f"host {host}: file receipt {id} capability {cols[4]} does not match inventory {row_case.capability}"]
    }
    if cols[17] != row_case.sha {
      out += [f"host {host}: file receipt {id} corpus file sha256 {cols[17]} does not match pinned {row_case.sha}"]
    }
    if cols[14] != commit or cols[14] != get_str(receipt_fields, "commit") {
      out += [f"host {host}: file receipt {id} commit {cols[14]} does not match host commit {commit}"]
    }
    if cols[15] != get_str(key_fields, "toolchain_digest") or cols[15] != get_str(receipt_fields, "toolchain_digest") {
      out += [f"host {host}: file receipt {id} toolchain digest {cols[15]} does not match host toolchain digest {get_str(receipt_fields, "toolchain_digest")}"]
    }
    if cols[16] != CORPUS_REVISION or cols[16] != get_str(receipt_fields, "corpus_revision") {
      out += [f"host {host}: file receipt {id} corpus revision {cols[16]} does not match host corpus revision {get_str(receipt_fields, "corpus_revision")}"]
    }
    if cols[18] != host {
      out += [f"host {host}: file receipt {id} host {cols[18]} does not match host {host}"]
    }
    if cols[19] != get_str(receipt_fields, "arch") {
      out += [f"host {host}: file receipt {id} host arch {cols[19]} does not match host arch {get_str(receipt_fields, "arch")}"]
    }
    if cols[20] != get_str(receipt_fields, "emulated") {
      out += [f"host {host}: file receipt {id} emulated {cols[20]} does not match host {get_str(receipt_fields, "emulated")}"]
    }
    if cols[21].trim() != get_str(receipt_fields, "cap_ms").trim() {
      out += [f"host {host}: file receipt {id} cap_ms {cols[21]} does not match execution config cap_ms {get_str(receipt_fields, "cap_ms")}"]
    }
    if cols[22].trim() != get_str(receipt_fields, "corpus_shards").trim() {
      out += [f"host {host}: file receipt {id} corpus_shards {cols[22]} does not match execution config shards {get_str(receipt_fields, "corpus_shards")}"]
    }
    if cols[23].trim() != get_str(receipt_fields, "pack_jobs").trim() {
      out += [f"host {host}: file receipt {id} pack_jobs {cols[23]} does not match execution config pack_jobs {get_str(receipt_fields, "pack_jobs")}"]
    }
    if cols[24] != get_str(receipt_fields, "exec_config_digest") {
      out += [f"host {host}: file receipt {id} execution config digest {cols[24]} does not match host execution config {get_str(receipt_fields, "exec_config_digest")}"]
    }
    if cols[25] != get_str(key_fields, "key_digest") {
      out += [f"host {host}: file receipt {id} key_digest {cols[25]} does not match file key {get_str(key_fields, "key_digest")}"]
    }
    sum_passed += passed
    sum_total += total
    if id == FROZEN_ZERO_RECORD_ID {
      if total == 0 and outcome == "unsupported" and executed == 0 and passed == 0 {
        zero_count += 1
      } else {
        out += [f"host {host}: corpus file {id} must be the verified zero-record unsupported exception (got {outcome} {passed}/{total})"]
      }
    } else {
      if outcome != "pass" {
        out += [f"host {host}: corpus file {id} is {outcome} {passed}/{total} (whole pass required)"]
      } else if executed <= 0 {
        out += [f"host {host}: corpus file {id} is partial (executed 0)"]
      } else if executed + skipped < total {
        out += [f"host {host}: corpus file {id} is partial (executed {executed} skipped {skipped} < total {total})"]
      } else if passed != total or divergent != 0 or unsupported != 0 or limited != 0 {
        out += [f"host {host}: corpus file {id} is not whole pass ({passed}/{total})"]
      } else {
        pass_count += 1
      }
    }
  }
  if seen.len() != CORPUS_FILES {
    out += [f"host {host}: file receipts count {seen.len()} != fixed denominator {CORPUS_FILES}"]
  }
  var missing = 0
  var first_missing = ""
  for {key, value} in manifest {
    if !(key in seen) {
      missing += 1
      if first_missing == "" { first_missing = key }
    }
  }
  if missing > 0 {
    out += [f"host {host}: missing file receipt for {missing} manifest ids (first {first_missing})"]
  }
  if pass_count != get_int(receipt_fields, "corpus_pass") {
    out += [f"host {host}: file receipts pass count {pass_count} != corpus_pass {get_int(receipt_fields, "corpus_pass")}"]
  }
  if zero_count != get_int(receipt_fields, "corpus_zero_record") {
    out += [f"host {host}: file receipts zero-record count {zero_count} != corpus_zero_record {get_int(receipt_fields, "corpus_zero_record")}"]
  }
  if sum_passed != get_int(receipt_fields, "corpus_records_passed") {
    out += [f"host {host}: file receipts records passed {sum_passed} != corpus records passed {get_int(receipt_fields, "corpus_records_passed")}"]
  }
  if sum_total != get_int(receipt_fields, "corpus_records_total") {
    out += [f"host {host}: file receipts records total {sum_total} != corpus records total {get_int(receipt_fields, "corpus_records_total")}"]
  }
  out
}

proc evaluate_summary(summary: Path, commit: Str, receipts_dir: Path) -> List[Str] {
  var out: List[Str] = []
  if !(summary.exists() ?? false) {
    out += [f"summary: missing qualification summary {summary.display()}"]
    return out
  }
  let text = match summary.read_text() {
    Ok(value) => value,
    Err(error) => {
      out += [f"summary: cannot read {summary.display()}: {error.message}"]
      return out
    },
  }
  let lines = text.split(separator: "\n")
  if lines.len() == 0 or lines[0] != SUMMARY_HEADER {
    out += ["summary: header does not match the qualification summary schema"]
  }
  var rows: Map[Str] = {}
  var index = 1
  while index < lines.len() {
    let line = lines[index]
    index += 1
    if line == "" { continue }
    if line.starts_with("#") { continue }
    let cells = line.split(separator: "\t")
    if cells.len() != 10 {
      out += [f"summary: malformed row ({cells.len()} columns): {line}"]
      continue
    }
    let host = cells[0]
    if host in rows {
      out += [f"summary: duplicate row for host {host}"]
      continue
    }
    rows[host] = line
  }
  for host in HOSTS {
    if !(host in rows) {
      out += [f"summary: missing row for host {host}"]
      continue
    }
    let row = rows[host]
    let cells = row.split(separator: "\t")
    if cells[9].trim() == "" {
      out += [f"summary: empty note for host {host}"]
    }
    let receipt_path = receipts_dir / (host + ".tsv")
    if !(receipt_path.exists() ?? false) {
      continue
    }
    let fields = parse_fields(receipt_path.read_text() ?? "")
    let expected_commit = get_str(fields, "commit")
    let expected_result = get_str(fields, "result")
    let corpus_accepted = (get_int(fields, "corpus_pass") + get_int(fields, "corpus_zero_record"))
    let expected_corpus_files = f"{corpus_accepted}/{get_str(fields, "corpus_files")}"
    let expected_corpus_records = f"{get_str(fields, "corpus_records_passed")}/{get_str(fields, "corpus_records_total")}"
    let expected_packs = f"{get_str(fields, "packs_pass")}/{get_str(fields, "packs_total")}"
    let expected_campaigns = pass_fail(check_ok(fields, "check_crash_campaign") and check_ok(fields, "check_wal_campaign"))
    let expected_replays = pass_fail(check_ok(fields, "check_replays"))
    let expected_freeze = pass_fail(check_ok(fields, "check_freeze"))
    if cells[1] != expected_commit or cells[1] != commit {
      out += [f"summary: host {host} commit {cells[1]} does not match receipt/expected commit {commit}"]
    }
    if cells[2] != expected_result {
      out += [f"summary: host {host} result {cells[2]} does not match receipt result {expected_result}"]
    }
    if cells[3] != expected_corpus_files {
      out += [f"summary: host {host} corpus_files {cells[3]} does not match receipt {expected_corpus_files}"]
    }
    if cells[4] != expected_corpus_records {
      out += [f"summary: host {host} corpus_records {cells[4]} does not match receipt {expected_corpus_records}"]
    }
    if cells[5] != expected_packs {
      out += [f"summary: host {host} packs {cells[5]} does not match receipt {expected_packs}"]
    }
    if cells[6] != expected_campaigns {
      out += [f"summary: host {host} campaigns {cells[6]} does not match receipt {expected_campaigns}"]
    }
    if cells[7] != expected_replays {
      out += [f"summary: host {host} replays {cells[7]} does not match receipt {expected_replays}"]
    }
    if cells[8] != expected_freeze {
      out += [f"summary: host {host} freeze {cells[8]} does not match receipt {expected_freeze}"]
    }
  }
  for {key, value} in rows {
    let host = key
    if !(host in HOSTS) {
      out += [f"summary: unexpected host row {host}"]
    }
  }
  out
}

proc main(...argv: List[Str]) {
  var receipts_arg = "conformance/receipts"
  var summary_arg = "conformance/qualification.tsv"
  var commit_arg = ""
  var index = 0
  while index < argv.len() {
    let item = argv[index]
    if item == "--receipts" {
      if index + 1 >= argv.len() { eprint "gate: --receipts needs a value"; exit 2 }
      receipts_arg = argv[index + 1]
      index += 2
    } else if item == "--summary" {
      if index + 1 >= argv.len() { eprint "gate: --summary needs a value"; exit 2 }
      summary_arg = argv[index + 1]
      index += 2
    } else if item == "--commit" {
      if index + 1 >= argv.len() { eprint "gate: --commit needs a value"; exit 2 }
      commit_arg = argv[index + 1]
      index += 2
    } else if item == "--help" {
      print "usage: gate.xsh [--receipts DIR] [--summary FILE] [--commit SHA]"
      exit 0
    } else {
      eprint f"gate: unknown argument {item}"
      exit 2
    }
  }
  var commit = commit_arg
  if commit == "" {
    commit = run.text git rev-parse HEAD
    commit = commit.trim()
  }
  let receipts_dir = fp"{receipts_arg}"
  let summary_path = fp"{summary_arg}"
  let packs = pack_names()
  let manifest = load_manifest()
  let cases = load_cases()
  let cases_sha = match fp"conformance/cases.tsv".read_text() {
    Ok(value) => sha256_text(value),
    Err(error) => { eprint f"gate: cannot read conformance/cases.tsv: {error.message}"; exit 2 },
  }
  let manifest_sha = match fp"dev/qualify/full-manifest.tsv".read_text() {
    Ok(value) => sha256_text(value),
    Err(error) => { eprint f"gate: cannot read dev/qualify/full-manifest.tsv: {error.message}"; exit 2 },
  }
  var unmet: List[Str] = []
  for host in HOSTS {
    unmet += evaluate_receipt(host, commit, receipts_dir, packs, cases_sha, manifest_sha)
    unmet += evaluate_file_receipts(host, commit, receipts_dir, manifest, cases)
  }
  unmet += evaluate_summary(summary_path, commit, receipts_dir)
  if unmet.len() == 0 {
    print "qualify-gate: OPEN (C6: every required host and required case passed)"
  } else {
    for line in unmet {
      print f"qualify-gate: unmet: {line}"
    }
    print f"qualify-gate: CLOSED: {unmet.len()} unmet requirement(s)"
    exit 1
  }
}
