##! Prints the fixed conformance manifest: one id and total record count per line for every smoke corpus file (records whose engine conditions apply, counted with the same parser the runner uses) and every pack (statement and query records counted as pack.sh counts them).

use sqllogictest

const ENGINE_NAME = "sqlite"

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

proc smoke_ids() -> Result[List[Str]] {
  let text = p"conformance/smoke.txt".read_text()?
  var ids: List[Str] = []
  for line in text.split(separator: "\n") {
    let trimmed = line.trim()
    if trimmed == "" or trimmed.starts_with("#") { continue }
    ids += [trimmed]
  }
  Ok(ids)
}

proc case_paths() -> Result[Map[Str, Str]] {
  let text = p"conformance/cases.tsv".read_text()?
  var paths: Map[Str, Str] = {}
  for line in text.split(separator: "\n") {
    if line == "" or line.starts_with("#") { continue }
    let fields = line.split(separator: "\t")
    if fields.len() >= 3 {
      paths[fields[0]] = fields[2]
    }
  }
  Ok(paths)
}

pure sorted_names(names: List[Str]) -> List[Str] {
  var out = names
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
  let corpus = find_corpus()
  var root = p"."
  match corpus {
    Ok(found) => { root = found },
    Err(message) => { eprint f"manifest: {message}"; exit 1 },
  }
  let ids = smoke_ids()?
  let paths = case_paths()?
  var lines: List[Str] = []
  for id in ids {
    match paths.get(id) {
      Ok(rel) => {
        let parsed = sqllogictest.parse_file(root / rel)?
        var total = 0
        for record in parsed.records {
          if record.kind != "statement" and record.kind != "query" { continue }
          if sqllogictest.is_skipped(record.conditions, ENGINE_NAME) { continue }
          total += 1
        }
        lines += [f"{id}\t{total}"]
      },
      Err(_) => { eprint f"manifest: smoke id {id} is not in conformance/cases.tsv"; exit 1 },
    }
  }
  let entries = fs.walk(p"tests/packs", gitignore: false, hidden: true)?.collect()
  var pack_names: List[Str] = []
  for entry in entries {
    if entry.kind == "file" and entry.name.ends_with(".test") {
      pack_names += [entry.name.byte_slice(0, entry.name.byte_len() - 5)]
    }
  }
  pack_names = sorted_names(pack_names)
  for pack in pack_names {
    let text = (p"tests/packs" / (pack + ".test")).read_text()?
    var count = 0
    for line in text.split(separator: "\n") {
      if line.starts_with("statement ") or line.starts_with("query ") {
        count += 1
      }
    }
    lines += [f"pack:{pack}\t{count}"]
  }
  print lines.join("\n")
}
