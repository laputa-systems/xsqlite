proc require(ok: Bool, message: Str) {
  if !ok { fail message }
}

let cwd = fs.cwd()?
let inv = cwd / "dev/inventory"
require((inv / "projects.tsv").exists()?, f"missing {inv}/projects.tsv; run from the worktree root")
require((inv / "statements.tsv").exists()?, f"missing {inv}/statements.tsv")
require((inv / "features.tsv").exists()?, f"missing {inv}/features.tsv")
require((inv / "runtime.tsv").exists()?, f"missing {inv}/runtime.tsv")
require((inv / "trace_statements.tsv").exists()?, f"missing {inv}/trace_statements.tsv")

require(args.len() == 1, "usage: verify.xsh ROOT")
let home = Path(args[0])

let project_lines = (inv / "projects.tsv").read_lines()?
require(project_lines.len() > 1, "projects.tsv has no rows")
let project_header = project_lines[0].split("\t")
require(project_header == ["project", "repository", "commit", "driver", "sqlite version if pinned", "status"], f"unexpected projects.tsv header: {project_lines[0]}")

var project_order: List[Str] = []
var project_paths: Map[Str] = {}
var project_commits: Map[Str] = {}
var project_status: Map[Str] = {}
for i in range(1, project_lines.len()) {
  let row = project_lines[i].split("\t")
  require(row.len() == 6, f"projects.tsv line {i + 1} has {row.len()} columns")
  let name = row[0]
  require(name != "", f"projects.tsv line {i + 1} has an empty project")
  require(!(name in project_order), f"duplicate project {name}")
  project_order += [name]
  project_paths[name] = row[1]
  project_commits[name] = row[2]
  project_status[name] = row[5]
  let repo = home / row[1]
  require(repo.exists()?, f"project path missing: {row[1]}")
  let commit = row[2]
  let found = run.capture --text git -C $repo.display() cat-file -t $commit
  require(found.status.ok and found.stdout.trim() == "commit", f"commit {row[2]} is missing from {row[1]}")
}

let feature_lines = (inv / "features.tsv").read_lines()?
require(feature_lines.len() > 1, "features.tsv has no rows")
let feature_header = feature_lines[0].split("\t")
require(feature_header == ["feature", "uses", "projects", "unlisted_use", "disposition", "reason"], f"unexpected features.tsv header: {feature_lines[0]}")

var feature_order: List[Str] = []
var known_features: Map[Bool] = {}
var recorded_uses: Map[Int] = {}
for i in range(1, feature_lines.len()) {
  let row = feature_lines[i].split("\t")
  require(row.len() == 6, f"features.tsv line {i + 1} has {row.len()} columns")
  let name = row[0]
  require(name != "", f"features.tsv line {i + 1} has an empty feature")
  require(!(name in feature_order), f"duplicate feature {name}")
  let disposition = row[4]
  require(disposition in ["required", "conditional", "excluded"], f"feature {name} has invalid disposition {disposition}")
  let uses = row[1].parse_int()?
  require(uses >= 0, f"feature {name} has negative uses")
  feature_order += [name]
  known_features[name] = true
  recorded_uses[name] = uses
}

let stmt_lines = (inv / "statements.tsv").read_lines()?
require(stmt_lines.len() > 1, "statements.tsv has no rows")
let stmt_header = stmt_lines[0].split("\t")
require(stmt_header == ["id", "project", "path", "line", "kind", "features", "dynamic", "evidence"], f"unexpected statements.tsv header: {stmt_lines[0]}")

var seen_ids: Map[Bool] = {}
var project_counts: Map[Int] = {}
var feature_counts: Map[Int] = {}
var file_cache: Map[List[Str]] = {}
let allowed_kinds = ["ddl", "dml", "query", "pragma", "txn", "api"]

for i in range(1, stmt_lines.len()) {
  let row = stmt_lines[i].split("\t")
  require(row.len() == 8, f"statements.tsv line {i + 1} has {row.len()} columns")
  let id = row[0]
  let project = row[1]
  let path = row[2]
  let line_text = row[3]
  let kind = row[4]
  let features_text = row[5]
  let dynamic = row[6]
  let evidence = row[7]
  require(id != "", f"statements.tsv line {i + 1} has an empty id")
  require(!(id in seen_ids), f"duplicate statement id {id} at line {i + 1}")
  seen_ids[id] = true
  require(project_paths.get(project) is Ok(_), f"statement {id} names unknown project {project}")
  require(kind in allowed_kinds, f"statement {id} has invalid kind {kind}")
  require(dynamic == "yes" or dynamic == "no", f"statement {id} has invalid dynamic {dynamic}")
  require(evidence != "", f"statement {id} has empty evidence")
  let line_no = line_text.parse_int()?
  require(line_no >= 1, f"statement {id} has invalid line {line_text}")

  let features = features_text.split(",")
  require(features.len() >= 1 and features_text != "", f"statement {id} has no features")
  for feature in features {
    require(feature != "", f"statement {id} has an empty feature token")
    require(known_features.get(feature) is Ok(_), f"statement {id} uses feature {feature} missing from features.tsv")
    feature_counts[feature] = (feature_counts.get(feature) ?? 0) + 1
  }
  project_counts[project] = (project_counts.get(project) ?? 0) + 1

  let repo_rel = project_paths.get(project) ?? ""
  let commit = project_commits.get(project) ?? ""
  require(repo_rel != "" and commit != "" and !commit.starts_with("none"), f"statement {id} project {project} has no repository commit")
  require(path != "", f"statement {id} has an empty path")
  let repo = home / repo_rel
  let spec = f"{commit}:{path}"
  let cache_key = f"{project}\t{path}"
  let lines = match file_cache.get(cache_key) {
    Ok(value) => value,
    Err(_) => {
      let shown = run.capture --text git -C $repo.display() show $spec
      require(shown.status.ok, f"statement {id}: git show {spec} failed for {project}: {shown.stderr.trim()}")
      let loaded = shown.stdout.lines()
      file_cache[cache_key] = loaded
      loaded
    }
  }
  require(line_no <= lines.len(), f"statement {id}: {project} {path} has {lines.len()} lines, recorded line {line_no}")
  let recorded_line = lines[line_no - 1]
  require(recorded_line.find(evidence) != null, f"statement {id}: evidence not on {project} {path}:{line_no}: expected {json.encode(evidence)?} in {json.encode(recorded_line)?}")
}

for feature in feature_order {
  let actual = feature_counts.get(feature) ?? 0
  let recorded = recorded_uses.get(feature) ?? 0
  require(actual == recorded, f"feature {feature} use count mismatch: features.tsv says {recorded}, statements.tsv has {actual}")
}

for feature in feature_order |> sort() {
  print f"feature\t{feature}\t{feature_counts.get(feature) ?? 0}"
}
for project in project_order {
  let count = project_counts.get(project) ?? 0
  if count > 0 or project in ["boxes", "laputa", "stats", "tinysentry"] {
    print f"project\t{project}\t{count}"
  }
}

let named = ["boxes", "laputa", "stats", "tinysentry"]
for project in named {
  let replay = inv / "replay" / f"{project}.sql"
  require(replay.exists()?, f"missing replay file {replay.display()}")
}

let runtime_lines = (inv / "runtime.tsv").read_lines()?
require(runtime_lines.len() > 1, "runtime.tsv has no rows")
let runtime_header = runtime_lines[0].split("\t")
require(runtime_header == ["consumer", "commit", "method", "reason", "statement_shapes", "database_settings"], f"unexpected runtime.tsv header: {runtime_lines[0]}")

var runtime_order: List[Str] = []
var runtime_shapes: Map[Int] = {}
var runtime_method: Map[Str] = {}
for i in range(1, runtime_lines.len()) {
  let row = runtime_lines[i].split("\t")
  require(row.len() == 6, f"runtime.tsv line {i + 1} has {row.len()} columns")
  let name = row[0]
  require(name != "", f"runtime.tsv line {i + 1} has an empty consumer")
  require(!(name in runtime_order), f"duplicate runtime consumer {name}")
  runtime_order += [name]
  require(name in project_order, f"runtime.tsv names unknown project {name}")
  require(row[1] == (project_commits.get(name) ?? ""), f"runtime.tsv consumer {name} commit does not match projects.tsv")
  let method = row[2]
  require(method in ["traced", "replayed", "not_run"], f"runtime.tsv consumer {name} has invalid method {method}")
  require(row[3] != "", f"runtime.tsv consumer {name} has an empty reason")
  require(row[3].find("/Users/") == null, f"runtime.tsv consumer {name} contains an absolute home path")
  require(row[5].find("/Users/") == null, f"runtime.tsv consumer {name} contains an absolute home path")
  let shapes = row[4].parse_int()?
  require(shapes >= 0, f"runtime.tsv consumer {name} has negative statement_shapes")
  require(row[5] != "", f"runtime.tsv consumer {name} has empty database_settings")
  runtime_shapes[name] = shapes
  runtime_method[name] = method
}
for project in project_order {
  require(project in runtime_order, f"runtime.tsv has no row for project {project}")
}

let trace_lines = (inv / "trace_statements.tsv").read_lines()?
require(trace_lines.len() > 1, "trace_statements.tsv has no rows")
let trace_header = trace_lines[0].split("\t")
require(trace_header == ["consumer", "shape", "features"], f"unexpected trace_statements.tsv header: {trace_lines[0]}")

var trace_counts: Map[Int] = {}
for i in range(1, trace_lines.len()) {
  let row = trace_lines[i].split("\t")
  require(row.len() == 3, f"trace_statements.tsv line {i + 1} has {row.len()} columns")
  let consumer = row[0]
  let shape = row[1]
  let features_text = row[2]
  require(runtime_shapes.get(consumer) is Ok(_), f"trace_statements.tsv line {i + 1} names unknown consumer {consumer}")
  require(shape != "", f"trace_statements.tsv line {i + 1} has an empty shape")
  require(shape.find("/Users/") == null, f"trace_statements.tsv line {i + 1} contains an absolute home path")
  require(features_text != "", f"trace_statements.tsv line {i + 1} has no features")
  let features = features_text.split(",")
  for feature in features {
    require(feature != "", f"trace_statements.tsv line {i + 1} has an empty feature token")
    require(known_features.get(feature) is Ok(_), f"trace_statements.tsv line {i + 1} uses feature {feature} missing from features.tsv")
  }
  trace_counts[consumer] = (trace_counts.get(consumer) ?? 0) + 1
}
for consumer in runtime_order {
  let counted = trace_counts.get(consumer) ?? 0
  let expected = runtime_shapes.get(consumer) ?? -1
  require(counted == expected, f"consumer {consumer} runtime.tsv says {expected} statement shapes, trace_statements.tsv has {counted}")
  let method = runtime_method.get(consumer) ?? ""
  if method == "not_run" {
    require(counted == 0, f"consumer {consumer} is not_run but trace_statements.tsv has {counted} shapes")
  } else {
    require(counted > 0, f"consumer {consumer} is {method} but trace_statements.tsv has no shapes")
  }
}

print f"runtime\t{runtime_lines.len() - 1}\ttrace\t{trace_lines.len() - 1}"
print f"verified\t{stmt_lines.len() - 1}\t{feature_order.len()}\t{project_order.len()}"