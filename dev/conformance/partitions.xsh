##! Prints the deterministic partition manifest for the large smoke corpus files listed in conformance/partitioned.txt. Each line is id, partition index, first applicable record, end (exclusive), records before the start that are statements replayed to rebuild the database state, and the file's applicable record total. The split is fixed size over applicable records, so every partition is independently replayable with run.xsh --records START:END --prefix-statements.

use sqllogictest

const CHUNK = 256
const ENGINE_NAME = "sqlite"

proc find_corpus() -> Result[Path, Str] {
  if (p".work/src/sqllogictest").exists() ?? false { return Ok(p".work/src/sqllogictest") }
  if (p"../../src/sqllogictest").exists() ?? false { return Ok(p"../../src/sqllogictest") }
  Err("cannot locate pinned sqllogictest corpus")
}

pure sorted_ids(ids: List[Str]) -> List[Str] {
  var out = ids
  var i = 1
  while i < out.len() {
    var j = i
    while j > 0 and out[j] < out[j - 1] {
      let temp = out[j]
      out[j] = out[j - 1]
      out[j - 1] = temp
      j -= 1
    }
    i += 1
  }
  out
}

proc main() {
  var root = p"."
  match find_corpus() {
    Ok(found) => { root = found },
    Err(message) => { eprint f"partitions: {message}"; exit 1 },
  }
  let text = p"conformance/partitioned.txt".read_text()?
  var ids: List[Str] = []
  for line in text.split(separator: "\n") {
    let trimmed = line.trim()
    if trimmed == "" or trimmed.starts_with("#") { continue }
    ids += [trimmed]
  }
  ids = sorted_ids(ids)
  let cases = p"conformance/cases.tsv".read_text()?
  var paths: Map[Str, Str] = {}
  for line in cases.split(separator: "\n") {
    if line == "" or line.starts_with("#") { continue }
    let fields = line.split(separator: "\t")
    if fields.len() >= 3 { paths[fields[0]] = fields[2] }
  }
  var lines: List[Str] = ["# id\tpartition\tstart\tend\tprefix_statements\ttotal"]
  for id in ids {
    let rel = match paths.get(id) {
      Ok(found) => found,
      Err(_) => {
        eprint f"partitions: {id} is not in conformance/cases.tsv"
        exit 1
      },
    }
    let parsed = sqllogictest.parse_file(root / rel)?
    var statement_flags: List[Bool] = []
    for record in parsed.records {
      if record.kind != "statement" and record.kind != "query" { continue }
      if sqllogictest.is_skipped(record.conditions, ENGINE_NAME) { continue }
      statement_flags += [record.kind == "statement"]
    }
    let applicable = statement_flags.len()
    var start = 0
    var partition = 0
    while start < applicable {
      let end = if start + CHUNK < applicable { start + CHUNK } else { applicable }
      var prefix_statements = 0
      var k = 0
      while k < start {
        if statement_flags[k] { prefix_statements += 1 }
        k += 1
      }
      lines += [f"{id}\t{partition}\t{start}\t{end}\t{prefix_statements}\t{applicable}"]
      start = end
      partition += 1
    }
  }
  print lines.join("\n")
}
