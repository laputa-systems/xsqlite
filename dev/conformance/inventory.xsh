##! Builds or verifies conformance/cases.tsv: one deterministic row per
##! pinned sqllogictest corpus file with id, source revision, path, SHA-256,
##! record counts, unit, capability, disposition and reason.
##! Unknown paths are unreviewed. Verification fails on missing, added or
##! changed corpus files.

use sqllogictest

const DEFAULT_REVISION = "c93ac416f05635ff5cc490009add936d9753d01d"
const DEFAULT_OUT = "conformance/cases.tsv"
const HEADER = "# id\tsource_revision\tpath\tsha256\tstatements\tqueries\tunit\tcapability\tdisposition\treason"

type FileRow = {rel: Str, path: Path}
type Inspection = {sha: Str, statements: Int, queries: Int}
type Classification = {unit: Str, capability: Str, disposition: Str, reason: Str}
type InvRow = {
  id: Str,
  source_revision: Str,
  path: Str,
  sha256: Str,
  statements: Int,
  queries: Int,
  unit: Str,
  capability: Str,
  disposition: Str,
  reason: Str
}

pure reviewed(unit: Str, capability: Str, reason: Str) -> Classification {
  Classification(unit: unit, capability: capability, disposition: "required", reason: reason)
}

pure conditional_feature(unit: Str, capability: Str, reason: Str) -> Classification {
  Classification(unit: unit, capability: capability, disposition: "conditional", reason: reason)
}

pure unreviewed(path: Str) -> Classification {
  Classification(unit: "qualification", capability: "unreviewed", disposition: "unreviewed",
                 reason: f"no reviewed inventory rule for {path}")
}

pure classify(rel: Str) -> Classification {
  var base = rel
  if base.starts_with("test/") {
    base = base.byte_slice(5)
  }
  if base.ends_with(".test") {
    base = base.byte_slice(0, base.byte_len() - 5)
  }
  if base == "select1" or base == "select2" or base == "select3" or base == "select4" or base == "select5" {
    return reviewed("select", "select", "pinned select corpus; required public SQL behavior")
  }
  if base.starts_with("evidence/") {
    let name = base.byte_slice(9)
    if name == "in1" or name == "in2" {
      return reviewed("select", "subquery", "pinned evidence corpus; required IN/subquery behavior")
    }
    if name == "slt_lang_aggfunc" {
      return reviewed("select", "aggregate", "pinned evidence corpus; required aggregate behavior")
    }
    if name == "slt_lang_update" or name == "slt_lang_replace" {
      return reviewed("dml", "dml", "pinned evidence corpus; required DML behavior")
    }
    if name == "slt_lang_createindex" or name == "slt_lang_dropindex" or name == "slt_lang_droptable" or name == "slt_lang_reindex" {
      return reviewed("catalog", "ddl", "pinned evidence corpus; required DDL and index behavior")
    }
    if name == "slt_lang_createtrigger" or name == "slt_lang_droptrigger" {
      return conditional_feature("catalog", "trigger", "trigger applicability awaits census; explicit refusal until admitted")
    }
    if name == "slt_lang_createview" or name == "slt_lang_dropview" {
      return conditional_feature("catalog", "view", "view applicability awaits census; explicit refusal until admitted")
    }
    return unreviewed(rel)
  }
  if base.starts_with("index/") {
    return reviewed("select", "index", "pinned index query corpus; required index semantics")
  }
  if base.starts_with("random/aggregates/") {
    return reviewed("select", "aggregate", "pinned random aggregate corpus; required aggregate semantics")
  }
  if base.starts_with("random/expr/") {
    return reviewed("select", "expression", "pinned random expression corpus; required expression semantics")
  }
  if base.starts_with("random/groupby/") {
    return reviewed("select", "group-by", "pinned random group-by corpus; required grouping semantics")
  }
  if base.starts_with("random/select/") {
    return reviewed("select", "select", "pinned random select corpus; required select semantics")
  }
  unreviewed(rel)
}

pure stable_id(rel: Str) -> Str {
  var base = rel
  if base.starts_with("test/") {
    base = base.byte_slice(5)
  }
  if base.ends_with(".test") {
    base = base.byte_slice(0, base.byte_len() - 5)
  }
  f"slt:{base}"
}

proc inspect(path: Path) -> Result[Inspection, Str] {
  let opened = path.read_prefix(sqllogictest.MAX_FILE_BYTES + 1)
  var read_failure = ""
  var data: Bytes = b""
  if let Err(error) = opened {
    read_failure = f"{path.display()}: {error.message}"
  }
  if let Ok(bytes) = opened {
    data = bytes
  }
  if read_failure != "" {
    return Err(read_failure)
  }
  if data.len() > sqllogictest.MAX_FILE_BYTES {
    return Err(f"{path.display()}: file exceeds {sqllogictest.MAX_FILE_BYTES} bytes")
  }
  let decoded = data.utf8()
  var decode_failure = ""
  var text = ""
  if let Err(error) = decoded {
    decode_failure = f"{path.display()}: invalid UTF-8: {error.message}"
  }
  if let Ok(value) = decoded {
    text = value
  }
  if decode_failure != "" {
    return Err(decode_failure)
  }
  let parsed_result = sqllogictest.parse_text(text, path.display())
  var parsed_ok = false
  var statements = 0
  var queries = 0
  var parse_failure = ""
  if let Err(error) = parsed_result {
    parse_failure = sqllogictest.describe_error(error)
  }
  if let Ok(parsed) = parsed_result {
    parsed_ok = true
    statements = parsed.statements
    queries = parsed.queries
  }
  if !parsed_ok {
    return Err(f"{path.display()}: {parse_failure}")
  }
  Ok(Inspection(sha: data.sha256().hex(), statements: statements, queries: queries))
}

proc discover(corpus_root: Path) -> List[FileRow] {
  let absolute = path.absolute(corpus_root)
  var root = corpus_root
  if let Ok(value) = absolute { root = value }
  let test_dir = root / "test"
  let entries = fs.walk(test_dir, gitignore: false, hidden: true)?.collect()
  var rows: List[FileRow] = []
  for entry in entries {
    if entry.kind == "file" and entry.name.ends_with(".test") {
      let rel = entry.path.relative_to(root).display()
      rows += [FileRow(rel: rel, path: entry.path)]
    }
  }
  rows |> sort-by .rel
}

proc find_corpus(explicit: Str) -> Result[Path, Str] {
  if explicit != "" {
    let path = fp"{explicit}"
    if path.exists() ?? false {
      return Ok(path)
    }
    return Err(f"corpus root does not exist: {explicit}")
  }
  let local = p".work/src/sqllogictest"
  if local.exists() ?? false {
    return Ok(local)
  }
  let worktree = p"../../src/sqllogictest"
  if worktree.exists() ?? false {
    return Ok(worktree)
  }
  Err("cannot locate pinned sqllogictest corpus (use --corpus)")
}

proc default_out() -> Path { p"conformance/cases.tsv" }

proc write_inventory(rows: List[FileRow], revision: Str, out: Path) -> Int {
  var lines: List[Str] = [HEADER]
  var required = 0
  var conditional = 0
  var excluded = 0
  var unreviewed_count = 0
  for row in rows {
    let inspected = inspect(row.path)
    var ok = false
    var value = Inspection(sha: "", statements: 0, queries: 0)
    var failure = ""
    if let Err(error) = inspected {
      failure = error
    }
    if let Ok(result) = inspected {
      ok = true
      value = result
    }
    if !ok {
      eprint f"inventory: {failure}"
      return 1
    }
    let class = classify(row.rel)
    if class.disposition == "required" { required += 1 }
    if class.disposition == "conditional" { conditional += 1 }
    if class.disposition == "excluded" { excluded += 1 }
    if class.disposition == "unreviewed" { unreviewed_count += 1 }
    let line = [stable_id(row.rel), revision, row.rel, value.sha, f"{value.statements}",
                f"{value.queries}", class.unit, class.capability, class.disposition, class.reason].join("\t")
    lines += [line]
  }
  out.parent().mkdir()?
  out.write_atomic(lines.join("\n") + "\n")?
  print f"inventory written: {out.display()} files={rows.len()} required={required} conditional={conditional} excluded={excluded} unreviewed={unreviewed_count}"
  0
}

proc read_inventory(path: Path) -> Result[List[InvRow], Str] {
  let opened = path.read_text()
  var failure = ""
  var text = ""
  if let Err(error) = opened {
    failure = f"cannot read {path.display()}: {error.message}"
  }
  if let Ok(value) = opened {
    text = value
  }
  if failure != "" {
    return Err(failure)
  }
  let raw = text.split("\n")
  var rows: List[InvRow] = []
  var seen: Map[Bool] = {}
  for index in range(raw.len()) {
    let line = raw[index]
    if line == "" or line.starts_with("#") {
      continue
    }
    let fields = line.split(separator: "\t")
    if fields.len() != 10 {
      return Err(f"{path.display()}:{index + 1}: expected 10 columns, found {fields.len()}")
    }
    let id = fields[0]
    if id in seen {
      return Err(f"{path.display()}:{index + 1}: duplicate id {id}")
    }
    seen[id] = true
    let statements = fields[4].parse_int() ?? -1
    let queries = fields[5].parse_int() ?? -1
    if statements < 0 or queries < 0 {
      return Err(f"{path.display()}:{index + 1}: invalid counts")
    }
    rows += [InvRow(id: id, source_revision: fields[1], path: fields[2], sha256: fields[3],
                    statements: statements, queries: queries, unit: fields[6],
                    capability: fields[7], disposition: fields[8], reason: fields[9])]
  }
  Ok(rows)
}

pure join_lines(items: List[Str]) -> Str {
  items.join("\n")
}

proc verify_inventory(rows: List[FileRow], out: Path) -> Int {
  let loaded = read_inventory(out)
  var inventory: List[InvRow] = []
  var load_failure = ""
  if let Err(error) = loaded {
    load_failure = error
  }
  if let Ok(value) = loaded {
    inventory = value
  }
  if load_failure != "" {
    eprint f"inventory: {load_failure}"
    return 1
  }
  var actual_by_path: Map[Inspection] = {}
  var problems: List[Str] = []
  for row in rows {
    let inspected = inspect(row.path)
    var ok = false
    var value = Inspection(sha: "", statements: 0, queries: 0)
    var failure = ""
    if let Err(error) = inspected {
      failure = error
    }
    if let Ok(result) = inspected {
      ok = true
      value = result
    }
    if !ok {
      problems += [f"inspect failed: {failure}"]
      continue
    }
    actual_by_path[row.rel] = value
  }
  var inventory_by_path: Map[InvRow] = {}
  for row in inventory {
    if row.path in inventory_by_path {
      problems += [f"duplicate inventory path: {row.path}"]
    }
    inventory_by_path[row.path] = row
  }
  for row in inventory {
    if !(row.path in actual_by_path) {
      problems += [f"missing corpus file: {row.path}"]
      continue
    }
    let value = actual_by_path[row.path] ?? Inspection(sha: "", statements: 0, queries: 0)
    if value.sha != row.sha256 {
      problems += [f"changed corpus file: {row.path} (sha256 {row.sha256} -> {value.sha})"]
    } else if value.statements != row.statements or value.queries != row.queries {
      problems += [f"changed corpus counts: {row.path} (statements {row.statements}->{value.statements}, queries {row.queries}->{value.queries})"]
    }
  }
  for row in rows {
    if !(row.rel in inventory_by_path) {
      problems += [f"added corpus file: {row.rel}"]
    }
  }
  if problems.len() > 0 {
    for problem in problems {
      eprint f"inventory verify: {problem}"
    }
    eprint f"inventory verify failed: {problems.len()} problem(s) against {out.display()}"
    return 1
  }
  print f"inventory verified: {out.display()} files={inventory.len()}"
  0
}

proc main() {
  var verify = false
  var revision = DEFAULT_REVISION
  var corpus_arg = ""
  var out_arg = ""
  var i = 0
  while i < args.len() {
    let arg = args[i]
    if arg == "--verify" {
      verify = true
      i += 1
    } else if arg == "--corpus" or arg == "--out" or arg == "--revision" {
      if i + 1 >= args.len() {
        eprint f"inventory: {arg} needs a value"
        exit 2
      }
      let value = args[i + 1]
      if arg == "--corpus" { corpus_arg = value }
      if arg == "--out" { out_arg = value }
      if arg == "--revision" { revision = value }
      i += 2
    } else {
      eprint f"inventory: unknown argument: {arg}"
      exit 2
    }
  }
  let corpus = find_corpus(corpus_arg)
  var corpus_root = p"."
  var corpus_failure = ""
  if let Err(error) = corpus {
    corpus_failure = error
  }
  if let Ok(path) = corpus {
    corpus_root = path
  }
  if corpus_failure != "" {
    eprint f"inventory: {corpus_failure}"
    exit 1
  }
  let out = if out_arg == "" { default_out() } else { fp"{out_arg}" }
  let rows = discover(corpus_root)
  if verify {
    exit verify_inventory(rows, out)
  }
  exit write_inventory(rows, revision, out)
}

main()
