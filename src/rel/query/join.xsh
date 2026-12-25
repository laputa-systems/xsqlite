##! Join layout planning: USING and NATURAL column merging, the combined scope and row slots, output display names, * and table.* expansion entries, and the synthetic comparison that tests USING equality.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.value

## A paired USING column, indexing the left and right row values.
export type UsingPair = {left: Int, right: Int}

## How one column of a joined row is computed from its two child rows. The boolean of JoinMerge prefers the right value for a RIGHT JOIN.
export enum JoinSlot { JoinLeft(Int), JoinRight(Int), JoinMerge(Int, Int, Bool) }

## A column entry for * or table.* expansion. name is the output spelling; key_name is the source column name used for duplicate detection.
export type StarEntry = {name: Str, key_name: Str, source: Str?, affinity: value.Affinity, collation: value.Collation, value_index: Int, needs_unique: Bool}

## One source name's own columns for table.* expansion.
export type StarSource = {source: Str, entries: List[StarEntry]}

## The compiled join shape: combined scope, display names, row assembly slots, USING pairs and star entries.
export type JoinLayout = {
  scope: relation.Scope,
  display_names: List[Str],
  needs_unique: List[Bool],
  width: Int,
  slots: List[JoinSlot],
  using_pairs: List[UsingPair],
  star_all: List[StarEntry],
  star_sources: List[StarSource],
}

## A synthetic two-sided comparison for USING columns.
export type UsingTest = {scope: relation.Scope, expr: ast.Expr?}

type SeenStar = {source: Str, name: Str}
type VisibleEntry = {column: relation.ScopeColumn, slot: JoinSlot, star_name: Str, scope_name: Str, needs_unique: Bool}
type HiddenEntry = {column: relation.ScopeColumn, slot: JoinSlot, display_name: Str, key_name: Str}

pure ascii_fold(text: Str) -> Str {
  var codes: List[Int] = []
  var index = 0
  let length = text.byte_len()
  while index < length {
    var byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 { byte += 32 }
    codes += [byte]
    index += 1
  }
  let packed = bytes.from_ints(codes) ?? b""
  packed.utf8() ?? text
}

pure ident_eq(left: Str, right: Str) -> Bool {
  ascii_fold(left) == ascii_fold(right)
}

pure name_in(names: List[Str], target: Str) -> Bool {
  for item in names {
    if ident_eq(item, target) { return true }
  }
  false
}

pure find_visible_column(scope: relation.Scope, name: Str) -> Int? {
  var index = 0
  while index < scope.columns.len() {
    let column = scope.columns[index]
    if !column.hidden and !column.rowid and ident_eq(column.name, name) {
      let found: Int? = index
      return found
    }
    index += 1
  }
  null
}

pure count_visible_column(scope: relation.Scope, name: Str) -> Int {
  var count = 0
  var index = 0
  while index < scope.columns.len() {
    let column = scope.columns[index]
    if !column.hidden and !column.rowid and ident_eq(column.name, name) {
      count += 1
    }
    index += 1
  }
  count
}

pure unique_name(base: Str, used: List[Str]) -> Str {
  if !name_in(used, base) { return base }
  var suffix = 1
  var chosen = false
  var result = base
  while !chosen {
    let candidate = base + ":" + f"{suffix}"
    if !name_in(used, candidate) {
      result = candidate
      chosen = true
    }
    suffix += 1
  }
  result
}

pure merge_star_source(existing: List[StarSource], source: Str, entries: List[StarEntry]) -> List[StarSource] {
  var out: List[StarSource] = []
  var found = false
  for item in existing {
    if !found and ident_eq(item.source, source) {
      out += [StarSource(source: item.source, entries: item.entries + entries)]
      found = true
    } else {
      out += [item]
    }
  }
  if !found {
    out += [StarSource(source: source, entries: entries)]
  }
  out
}

pure skip_right_star_entry(entry_index: Int, left_scope: relation.Scope, right_scope: relation.Scope, pairs: List[UsingPair]) -> Bool {
  var p = 0
  while p < pairs.len() {
    if pairs[p].right == entry_index {
      let left_column = left_scope.columns[pairs[p].left]
      let right_column = right_scope.columns[entry_index]
      if left_column.source != null and right_column.source != null and ident_eq(left_column.source ?? "", right_column.source ?? "") {
        return true
      }
    }
    p += 1
  }
  false
}

pure fallback_visible() -> VisibleEntry {
  VisibleEntry(column: relation.ScopeColumn(source: null, name: "", affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false), slot: JoinLeft(0), star_name: "", scope_name: "", needs_unique: false)
}

## Builds the combined scope, display names, row slots and star entries for joining two compiled sources.
export proc layout_join(left_scope: relation.Scope, right_scope: relation.Scope, left_display_names: List[Str], right_display_names: List[Str], left_needs_unique: List[Bool], right_needs_unique: List[Bool], left_stars: List[StarSource], right_stars: List[StarSource], natural: Bool, using_columns: List[Str], prefer_right: Bool, ambiguous_left: Bool, disambiguate: Bool, mark_unique: Bool) -> Result[JoinLayout, failure.DbError] {
  var pairs: List[UsingPair] = []
  if using_columns.len() > 0 {
    var seen_names: List[Str] = []
    for column_name in using_columns {
      if !name_in(seen_names, column_name) {
        seen_names += [column_name]
        if ambiguous_left and count_visible_column(left_scope, column_name) > 1 {
          return Err(failure.DbError.Sql(message: "ambiguous reference to " + column_name + " in USING()"))
        }
        let left_index = find_visible_column(left_scope, column_name)
        let right_index = find_visible_column(right_scope, column_name)
        if left_index == null or right_index == null {
          return Err(failure.DbError.Sql(message: "cannot join using column " + column_name + " - column not present in both tables"))
        }
        pairs += [UsingPair(left: left_index ?? 0, right: right_index ?? 0)]
      }
    }
  } else if natural {
    var seen_names: List[Str] = []
    var index = 0
    while index < left_scope.columns.len() {
      let column = left_scope.columns[index]
      if !column.hidden and !column.rowid and !name_in(seen_names, column.name) {
        seen_names += [column.name]
        let right_index = find_visible_column(right_scope, column.name)
        if right_index != null {
          if ambiguous_left and count_visible_column(left_scope, column.name) > 1 {
            return Err(failure.DbError.Sql(message: "ambiguous reference to " + column.name + " in USING()"))
          }
          pairs += [UsingPair(left: index, right: right_index ?? 0)]
        }
      }
      index += 1
    }
  }

  var left_partner: Map[Int] = {}
  var right_partner: Map[Int] = {}
  for pair in pairs {
    left_partner[f"{pair.left}"] = pair.right
    right_partner[f"{pair.right}"] = pair.left
  }

  var merged_by_left: Map[VisibleEntry] = {}
  for pair in pairs {
    let left_column = left_scope.columns[pair.left]
    let right_column = right_scope.columns[pair.right]
    var merged_meta = relation.ScopeColumn(source: null, name: left_column.name, affinity: left_column.affinity, collation: left_column.collation, hidden: false, rowid: false)
    if prefer_right {
      merged_meta = relation.ScopeColumn(source: null, name: right_column.name, affinity: right_column.affinity, collation: right_column.collation, hidden: false, rowid: false)
    }
    let left_display = if pair.left < left_display_names.len() { left_display_names[pair.left] } else { left_column.name }
    let right_display = if pair.right < right_display_names.len() { right_display_names[pair.right] } else { right_column.name }
    let scope_name = if prefer_right { right_display } else { left_display }
    let entry = VisibleEntry(column: merged_meta, slot: JoinMerge(pair.left, pair.right, prefer_right), star_name: left_display, scope_name: scope_name, needs_unique: mark_unique)
    merged_by_left[f"{pair.left}"] = entry
  }

  var left_normal: List[VisibleEntry] = []
  var left_plain: List[VisibleEntry] = []
  var left_index = 0
  while left_index < left_scope.columns.len() {
    let column = left_scope.columns[left_index]
    if !column.hidden {
      let partner = left_partner.get(f"{left_index}") ?? -1
      if partner >= 0 {
        left_normal += [merged_by_left.get(f"{left_index}") ?? fallback_visible()]
      } else {
        let display_name = if left_index < left_display_names.len() { left_display_names[left_index] } else { column.name }
        let left_unique = if left_index < left_needs_unique.len() { left_needs_unique[left_index] } else { false }
        let entry = VisibleEntry(column: column, slot: JoinLeft(left_index), star_name: display_name, scope_name: display_name, needs_unique: left_unique)
        left_plain += [entry]
        left_normal += [entry]
      }
    }
    left_index += 1
  }

  var right_entries: List[VisibleEntry] = []
  var right_index = 0
  while right_index < right_scope.columns.len() {
    let column = right_scope.columns[right_index]
    if !column.hidden {
      let partner = right_partner.get(f"{right_index}") ?? -1
      if partner < 0 {
        let display_name = if right_index < right_display_names.len() { right_display_names[right_index] } else { column.name }
        let right_unique = if right_index < right_needs_unique.len() { right_needs_unique[right_index] } else { false }
        right_entries += [VisibleEntry(column: column, slot: JoinRight(right_index), star_name: display_name, scope_name: display_name, needs_unique: right_unique)]
      }
    }
    right_index += 1
  }

  var visible_entries = left_normal + right_entries
  if disambiguate and pairs.len() > 0 {
    var paired_entries: List[VisibleEntry] = []
    for pair in pairs {
      paired_entries += [merged_by_left.get(f"{pair.left}") ?? fallback_visible()]
    }
    visible_entries = paired_entries + left_plain + right_entries
  }

  var left_map: Map[Int] = {}
  var right_map: Map[Int] = {}
  var visible_index = 0
  while visible_index < visible_entries.len() {
    let entry = visible_entries[visible_index]
    match entry.slot {
      JoinLeft(index) => { left_map[f"{index}"] = visible_index },
      JoinRight(index) => { right_map[f"{index}"] = visible_index },
      JoinMerge(_, _, _) => {},
    }
    visible_index += 1
  }

  var hidden_entries: List[HiddenEntry] = []
  left_index = 0
  while left_index < left_scope.columns.len() {
    let column = left_scope.columns[left_index]
    let partner = left_partner.get(f"{left_index}") ?? -1
    if column.hidden or partner >= 0 {
      let display_name = if left_index < left_display_names.len() { left_display_names[left_index] } else { column.name }
      let hidden_column = relation.ScopeColumn(source: column.source, name: column.name, affinity: column.affinity, collation: column.collation, hidden: true, rowid: column.rowid)
      left_map[f"{left_index}"] = visible_entries.len() + hidden_entries.len()
      hidden_entries += [HiddenEntry(column: hidden_column, slot: JoinLeft(left_index), display_name: display_name, key_name: column.name)]
    }
    left_index += 1
  }

  right_index = 0
  while right_index < right_scope.columns.len() {
    let column = right_scope.columns[right_index]
    let partner = right_partner.get(f"{right_index}") ?? -1
    if column.hidden or partner >= 0 {
      let display_name = if right_index < right_display_names.len() { right_display_names[right_index] } else { column.name }
      let hidden_column = relation.ScopeColumn(source: column.source, name: column.name, affinity: column.affinity, collation: column.collation, hidden: true, rowid: column.rowid)
      right_map[f"{right_index}"] = visible_entries.len() + hidden_entries.len()
      hidden_entries += [HiddenEntry(column: hidden_column, slot: JoinRight(right_index), display_name: display_name, key_name: column.name)]
    }
    right_index += 1
  }

  if disambiguate {
    var used: List[Str] = []
    var new_visible: List[VisibleEntry] = []
    for entry in visible_entries {
      if entry.column.rowid {
        new_visible += [entry]
      } else {
        let chosen = unique_name(entry.star_name, used)
        used += [chosen]
        new_visible += [VisibleEntry(column: entry.column, slot: entry.slot, star_name: chosen, scope_name: chosen, needs_unique: entry.needs_unique)]
      }
    }
    visible_entries = new_visible
    var new_hidden: List[HiddenEntry] = []
    for entry in hidden_entries {
      let chosen = unique_name(entry.display_name, used)
      used += [chosen]
      new_hidden += [HiddenEntry(column: entry.column, slot: entry.slot, display_name: chosen, key_name: entry.key_name)]
    }
    hidden_entries = new_hidden
  }

  var scope_columns: List[relation.ScopeColumn] = []
  var display_names: List[Str] = []
  var needs_unique: List[Bool] = []
  var slots: List[JoinSlot] = []
  for entry in visible_entries {
    scope_columns += [entry.column]
    display_names += [entry.scope_name]
    needs_unique += [entry.needs_unique]
    slots += [entry.slot]
  }
  for entry in hidden_entries {
    scope_columns += [entry.column]
    display_names += [entry.display_name]
    needs_unique += [false]
    slots += [entry.slot]
  }
  let scope = relation.Scope(columns: scope_columns)

  var star_all: List[StarEntry] = []
  var vindex = 0
  while vindex < visible_entries.len() {
    let entry = visible_entries[vindex]
    if !entry.column.rowid {
      star_all += [StarEntry(name: entry.star_name, key_name: entry.column.name, source: entry.column.source, affinity: entry.column.affinity, collation: entry.column.collation, value_index: vindex, needs_unique: entry.needs_unique)]
    }
    vindex += 1
  }

  var star_sources: List[StarSource] = []
  for item in left_stars {
    var mapped: List[StarEntry] = []
    for entry in item.entries {
      let mapped_index = left_map.get(f"{entry.value_index}") ?? entry.value_index
      var mapped_name = entry.name
      if mapped_index < visible_entries.len() {
        mapped_name = visible_entries[mapped_index].star_name
      } else if mapped_index < scope_columns.len() {
        mapped_name = display_names[mapped_index]
      }
      mapped += [StarEntry(name: mapped_name, key_name: entry.key_name, source: entry.source, affinity: entry.affinity, collation: entry.collation, value_index: mapped_index, needs_unique: entry.needs_unique)]
    }
    star_sources = merge_star_source(star_sources, item.source, mapped)
  }
  for item in right_stars {
    var mapped: List[StarEntry] = []
    for entry in item.entries {
      if !skip_right_star_entry(entry.value_index, left_scope, right_scope, pairs) {
        let mapped_index = right_map.get(f"{entry.value_index}") ?? entry.value_index
        var mapped_name = entry.name
        if mapped_index < visible_entries.len() {
          mapped_name = visible_entries[mapped_index].star_name
        } else if mapped_index < scope_columns.len() {
          mapped_name = display_names[mapped_index]
        }
        mapped += [StarEntry(name: mapped_name, key_name: entry.key_name, source: entry.source, affinity: entry.affinity, collation: entry.collation, value_index: mapped_index, needs_unique: entry.needs_unique)]
      }
    }
    star_sources = merge_star_source(star_sources, item.source, mapped)
  }

  Ok(JoinLayout(scope: scope, display_names: display_names, needs_unique: needs_unique, width: scope_columns.len(), slots: slots, using_pairs: pairs, star_all: star_all, star_sources: star_sources))
}

## Builds one combined row from the child rows through the layout's slots.
export pure build_row(layout: JoinLayout, left_row: List[value.Value], right_row: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  for slot in layout.slots {
    match slot {
      JoinLeft(index) => {
        out += [left_row[index]]
      },
      JoinRight(index) => {
        out += [right_row[index]]
      },
      JoinMerge(left_index, right_index, prefer_right) => {
        if prefer_right {
          out += [right_row[right_index]]
        } else {
          let left_value = left_row[left_index]
          match left_value {
            value.SqlNull => { out += [right_row[right_index]] },
            else => { out += [left_value] },
          }
        }
      },
    }
  }
  out
}

## Builds the synthetic scope and equality expression that compares each USING column pair with the ordinary comparison affinity and collation.
export proc using_test(layout: JoinLayout, left_scope: relation.Scope, right_scope: relation.Scope) -> UsingTest {
  if layout.using_pairs.len() == 0 {
    return UsingTest(scope: relation.Scope(columns: []), expr: null)
  }
  var columns: List[relation.ScopeColumn] = []
  var expr: ast.Expr? = null
  var index = 0
  for pair in layout.using_pairs {
    let left_column = left_scope.columns[pair.left]
    let right_column = right_scope.columns[pair.right]
    let left_name = f"l{index}"
    let right_name = f"r{index}"
    columns += [relation.ScopeColumn(source: "join_left", name: left_name, affinity: left_column.affinity, collation: left_column.collation, hidden: false, rowid: false)]
    columns += [relation.ScopeColumn(source: "join_right", name: right_name, affinity: right_column.affinity, collation: right_column.collation, hidden: false, rowid: false)]
    let left_ref = ast.Column(ast.ColumnRef(schema: null, table: "join_left", name: left_name, double_quoted: false))
    let right_ref = ast.Column(ast.ColumnRef(schema: null, table: "join_right", name: right_name, double_quoted: false))
    let comparison = ast.Binary(ast.Equal, left_ref, right_ref)
    if expr == null {
      expr = comparison
    } else {
      expr = ast.Binary(ast.LogicalAnd, expr ?? comparison, comparison)
    }
    index += 1
  }
  UsingTest(scope: relation.Scope(columns: columns), expr: expr)
}

## Builds the values matching the synthetic using_test scope order.
export pure using_values(layout: JoinLayout, left_row: List[value.Value], right_row: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  for pair in layout.using_pairs {
    out += [left_row[pair.left]]
    out += [right_row[pair.right]]
  }
  out
}

## Rejects star entries whose source column name repeats within one source name as SQLite does.
export proc check_star_entries(entries: List[StarEntry]) -> Result[Unit, failure.DbError] {
  var seen: List[SeenStar] = []
  for entry in entries {
    if entry.source != null {
      let source_name = entry.source ?? ""
      for previous in seen {
        if ident_eq(previous.source, source_name) and ident_eq(previous.name, entry.key_name) {
          return Err(failure.DbError.Sql(message: "ambiguous column name: main." + source_name + "." + entry.key_name))
        }
      }
      seen += [SeenStar(source: source_name, name: entry.key_name)]
    }
  }
  Ok(())
}
