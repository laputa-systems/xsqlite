proc require(ok: Bool, message: Str) {
  if !ok { fail message }
}

let cwd = fs.cwd()?
let inv = cwd / "dev/inventory"
require((inv / "projects.tsv").exists()?, f"missing {inv}/projects.tsv; run from the worktree root")
require((inv / "statements.tsv").exists()?, f"missing {inv}/statements.tsv")
require((inv / "features.tsv").exists()?, f"missing {inv}/features.tsv")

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

print f"verified\t{stmt_lines.len() - 1}\t{feature_order.len()}\t{project_order.len()}"