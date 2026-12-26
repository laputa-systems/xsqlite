##! Verifies the frozen scope denominator and the required-feature-to-test
##! mapping: conformance/cases.tsv, dev/inventory/features.tsv,
##! conformance/scope.tsv and conformance/suites.tsv, plus the pack count.

proc require(ok: Bool, message: Str) {
  if !ok { fail message }
}

proc count_dispositions(rows: List[List[Str]], column: Int, allowed: List[Str]) -> Map[Int] {
  var counts: Map[Int] = {}
  for item in allowed {
    counts[item] = 0
  }
  for row in rows {
    let disposition = row[column]
    require(disposition in allowed, f"invalid disposition {disposition}")
    let current = counts.get(disposition) ?? 0
    counts[disposition] = current + 1
  }
  counts
}

let cwd = fs.cwd()?
require((cwd / "conformance/cases.tsv").exists()?, "run from the worktree root")

let case_lines = (cwd / "conformance/cases.tsv").read_lines()?
let case_header = case_lines[0].split("\t")
require(case_header == ["# id", "source_revision", "path", "sha256", "statements", "queries", "unit", "capability", "disposition", "reason"], f"unexpected cases.tsv header: {case_lines[0]}")
var case_rows: List[List[Str]] = []
var case_ids: Map[Bool] = {}
var conditional_ids: List[Str] = []
for i in range(1, case_lines.len()) {
  let row = case_lines[i].split("\t")
  require(row.len() == 10, f"cases.tsv line {i + 1} has {row.len()} columns")
  require(!(row[0] in case_ids), f"duplicate case id {row[0]}")
  case_ids[row[0]] = true
  require(row[9] != "", f"cases.tsv line {i + 1} has an empty reason")
  require(row[6] in ["select", "dml", "catalog"], f"cases.tsv line {i + 1} has invalid unit {row[6]}")
  require(row[7] in ["index", "aggregate", "expression", "select", "group-by", "ddl", "dml", "subquery", "trigger", "view"], f"cases.tsv line {i + 1} has invalid capability {row[7]}")
  require(row[4].parse_int()? >= 0, f"cases.tsv line {i + 1} has negative statements")
  require(row[5].parse_int()? >= 0, f"cases.tsv line {i + 1} has negative queries")
  if row[8] == "conditional" { conditional_ids += [row[0]] }
  case_rows += [row]
}
require(case_rows.len() == 622, f"cases.tsv has {case_rows.len()} rows, expected 622")
let case_counts = count_dispositions(case_rows, 8, ["required", "conditional", "excluded"])
require((case_counts.get("required") ?? 0) == 618, "cases.tsv required count is not 618")
require((case_counts.get("conditional") ?? 0) == 4, "cases.tsv conditional count is not 4")
require((case_counts.get("excluded") ?? 0) == 0, "cases.tsv excluded count is not 0")
let expected_conditional = [
  "slt:evidence/slt_lang_createtrigger",
  "slt:evidence/slt_lang_createview",
  "slt:evidence/slt_lang_droptrigger",
  "slt:evidence/slt_lang_dropview",
]
require(conditional_ids == expected_conditional, f"conditional cases changed: {conditional_ids.join(",")}")

let feature_lines = (cwd / "dev/inventory/features.tsv").read_lines()?
let feature_header = feature_lines[0].split("\t")
require(feature_header == ["feature", "uses", "projects", "unlisted_use", "disposition", "reason"], f"unexpected features.tsv header: {feature_lines[0]}")
var feature_rows: List[List[Str]] = []
var feature_order: List[Str] = []
var feature_disposition: Map[Str] = {}
for i in range(1, feature_lines.len()) {
  let row = feature_lines[i].split("\t")
  require(row.len() == 6, f"features.tsv line {i + 1} has {row.len()} columns")
  require(!(row[0] in feature_disposition), f"duplicate feature {row[0]}")
  require(row[1].parse_int()? >= 0, f"feature {row[0]} has negative uses")
  require(row[3] in ["yes", "no"], f"feature {row[0]} has invalid unlisted_use {row[3]}")
  require(row[4] in ["required", "conditional", "excluded"], f"feature {row[0]} has invalid disposition {row[4]}")
  require(row[5] != "", f"feature {row[0]} has an empty reason")
  feature_order += [row[0]]
  feature_disposition[row[0]] = row[4]
  feature_rows += [row]
}
require(feature_rows.len() == 392, f"features.tsv has {feature_rows.len()} rows, expected 392")
let feature_counts = count_dispositions(feature_rows, 4, ["required", "conditional", "excluded"])
require((feature_counts.get("required") ?? 0) == 255, "features.tsv required count is not 255")
require((feature_counts.get("conditional") ?? 0) == 127, "features.tsv conditional count is not 127")
require((feature_counts.get("excluded") ?? 0) == 10, "features.tsv excluded count is not 10")

let scope_lines = (cwd / "conformance/scope.tsv").read_lines()?
let scope_header = scope_lines[0].split("\t")
require(scope_header == ["# feature", "uses", "projects", "unlisted_use", "disposition", "status", "tests", "reason", "note"], f"unexpected scope.tsv header: {scope_lines[0]}")
var scope_rows = 0
var covered = 0
var blockers = 0
var conditional = 0
var excluded = 0
var blockers_list: List[Str] = []
var referenced_tests: Map[Bool] = {}
for i in range(1, scope_lines.len()) {
  let row = scope_lines[i].split("\t")
  require(row.len() == 9, f"scope.tsv line {i + 1} has {row.len()} columns")
  let feature = row[0]
  require(i - 1 < feature_order.len(), f"scope.tsv has more rows than features.tsv at {feature}")
  require(feature == feature_order[i - 1], f"scope.tsv feature order differs at line {i + 1}: {feature}")
  let source = feature_rows[i - 1]
  require(row[1] == source[1] and row[2] == source[2] and row[3] == source[3], f"scope.tsv uses/projects/unlisted differ for {feature}")
  require(row[4] == source[4], f"scope.tsv disposition differs for {feature}")
  require(row[7] == source[5], f"scope.tsv reason differs for {feature}")
  require(row[8] != "", f"scope.tsv line {i + 1} has an empty note")
  scope_rows += 1
  if row[4] == "required" {
    if row[5] == "covered" {
      covered += 1
      require(row[6] != "-" and row[6] != "BLOCKER", f"required feature {feature} is covered without a test")
      for item in row[6].split(",") {
        require(item.starts_with("tests/") or item.starts_with("dev/"), f"test path for {feature} is outside tests or dev: {item}")
        let path = fp"{item}"
        require(path.exists()?, f"test path for {feature} is missing: {item}")
        require(!path.is_dir()?, f"test path for {feature} is a directory: {item}")
        referenced_tests[item] = true
      }
    } else if row[5] == "blocker" {
      blockers += 1
      require(row[6] == "BLOCKER", f"blocker {feature} must name BLOCKER in tests")
      blockers_list += [feature]
    } else {
      require(false, f"required feature {feature} has invalid status {row[5]}")
    }
  } else if row[4] == "conditional" {
    conditional += 1
    require(row[5] == "conditional" and row[6] == "-", f"conditional feature {feature} has invalid status or tests")
  } else {
    excluded += 1
    require(row[5] == "excluded" and row[6] == "-", f"excluded feature {feature} has invalid status or tests")
  }
}
require(scope_rows == 392, f"scope.tsv has {scope_rows} rows, expected 392")
require(covered == 248, f"scope.tsv covered count is {covered}, expected 248")
require(blockers == 7, f"scope.tsv blocker count is {blockers}, expected 7")
require(conditional == 127, f"scope.tsv conditional count is {conditional}, expected 127")
require(excluded == 10, f"scope.tsv excluded count is {excluded}, expected 10")

let suite_lines = (cwd / "conformance/suites.tsv").read_lines()?
let suite_header = suite_lines[0].split("\t")
require(suite_header == ["# family", "owner", "disposition", "reason", "tests"], f"unexpected suites.tsv header: {suite_lines[0]}")
var suite_rows = 0
var suite_families: Map[Bool] = {}
var suites_required = 0
var suites_conditional = 0
var suites_excluded = 0
for i in range(1, suite_lines.len()) {
  let row = suite_lines[i].split("\t")
  require(row.len() == 5, f"suites.tsv line {i + 1} has {row.len()} columns")
  require(!(row[0] in suite_families), f"duplicate suite family {row[0]}")
  suite_families[row[0]] = true
  require(row[3] != "", f"suites.tsv line {i + 1} has an empty reason")
  if row[2] == "required" {
    suites_required += 1
    require(row[4] != "-" and row[4] != "", f"required suite {row[0]} has no tests")
  } else if row[2] == "conditional" {
    suites_conditional += 1
    require(row[4] != "-" and row[4] != "", f"conditional suite {row[0]} has no tests")
  } else if row[2] == "excluded" {
    suites_excluded += 1
  } else {
    require(false, f"suite {row[0]} has invalid disposition {row[2]}")
  }
  suite_rows += 1
}
require(suite_rows == 9, f"suites.tsv has {suite_rows} rows, expected 9")
require(suites_required == 6, f"suites.tsv required count is {suites_required}, expected 6")
require(suites_conditional == 2, f"suites.tsv conditional count is {suites_conditional}, expected 2")
require(suites_excluded == 1, f"suites.tsv excluded count is {suites_excluded}, expected 1")

let packs = p"tests/packs".glob("*.test")?
require(packs.len() == 22, f"tests/packs has {packs.len()} packs, expected 22")
for pack in packs {
  require(referenced_tests.get(pack.display()) is Ok(_), f"pack is not mapped to any required feature: {pack.display()}")
}

let case_required = case_counts.get("required") ?? 0
let case_conditional = case_counts.get("conditional") ?? 0
let case_excluded = case_counts.get("excluded") ?? 0
let feature_required = feature_counts.get("required") ?? 0
let feature_conditional = feature_counts.get("conditional") ?? 0
let feature_excluded = feature_counts.get("excluded") ?? 0
print f"freeze: cases={case_rows.len()} required={case_required} conditional={case_conditional} excluded={case_excluded}"
print f"freeze: features={feature_rows.len()} required={feature_required} conditional={feature_conditional} excluded={feature_excluded}"
print f"freeze: scope covered={covered} blockers={blockers} conditional={conditional} excluded={excluded}"
print f"freeze: suites={suite_rows} required={suites_required} conditional={suites_conditional} excluded={suites_excluded} packs={packs.len()}"
let blocker_text = blockers_list.join(",")
print f"freeze: blockers={blocker_text}"
