##! Prints the fixed full-corpus manifest: one id and total applicable record
##! count per line for every file in conformance/cases.tsv, counted with the
##! sqllogictest parser the conformance runner uses and the sqlite engine
##! condition filter, so the denominator is independent of any report.

use dev.conformance.sqllogictest

const ENGINE_NAME = "sqlite"
const EXPECTED_CASES = 622

proc find_corpus() -> Result[Path, Str] {
  let local = p".work/src/sqllogictest"
  if local.exists() ?? false {
    return Ok(local)
  }
  let worktree = p"../../src/sqllogictest"
  if worktree.exists() ?? false {
    return Ok(worktree)
  }
  Err("cannot locate pinned sqllogictest corpus")
}

proc main(...argv: List[Str]) {
  var inventory = "conformance/cases.tsv"
  if argv.len() > 0 {
    inventory = argv[0]
  }
  let corpus = find_corpus()
  var root = p"."
  match corpus {
    Ok(found) => { root = found },
    Err(message) => { eprint f"manifest: {message}"; exit 1 },
  }
  let text = fp"{inventory}".read_text()?
  var lines: List[Str] = []
  var count = 0
  for line in text.split(separator: "\n") {
    if line == "" or line.starts_with("#") { continue }
    let fields = line.split(separator: "\t")
    if fields.len() < 3 { continue }
    let id = fields[0]
    let rel = fields[2]
    let parsed = sqllogictest.parse_file(root / rel)?
    var total = 0
    for record in parsed.records {
      if record.kind != "statement" and record.kind != "query" { continue }
      if sqllogictest.is_skipped(record.conditions, ENGINE_NAME) { continue }
      total += 1
    }
    lines += [f"{id}\t{total}"]
    count += 1
  }
  if inventory == "conformance/cases.tsv" and count != EXPECTED_CASES {
    eprint f"manifest: expected {EXPECTED_CASES} cases, got {count}"
    exit 1
  }
  print lines.join("\n")
}
