##! Window functions over sorted partitions. Rows arrive already sorted by the partition keys and then by the order keys, so the operator holds one partition at a time, up to limits.sort_rows. Each call computes one result column appended to every input row. Frames follow SQLite's ROWS, RANGE and GROUPS units with EXCLUDE; RANGE boundaries compare the order key against the current key adjusted by the offset in SQLite's storage-class order, and non-numeric order keys treat both bounds as the current key. The default frame is RANGE UNBOUNDED PRECEDING TO CURRENT ROW with order keys, otherwise the whole partition. Errors carry SQLite's messages for invalid frames, offsets, arities, ntile and nth_value arguments, aggregate lookup and FILTER misuse.

use src.contracts.failure
use src.contracts.relation
use src.contracts.transaction
use src.contracts.value
use src.rel.functions.aggregate
use src.rel.operators.sort
use src.rel.value.arithmetic
use src.rel.value.compare
use src.rel.value.number

## One PARTITION BY key: a zero-based column index and its collation.
export type PartitionKey = {column: Int, collation: value.Collation}

## How a frame boundary counts rows within a partition.
export enum FrameUnit { Rows, Range, Groups }

## One frame boundary. Preceding and Following carry the offset value so the operator validates it with SQLite's integer or number rules.
export enum FrameBound { UnboundedPreceding, Preceding(value.Value), CurrentRow, Following(value.Value), UnboundedFollowing }

## Rows removed from a window frame after its bounds are resolved.
export enum FrameExclude { ExcludeNoOthers, ExcludeCurrentRow, ExcludeGroup, ExcludeTies }

## A window frame: unit, start and end bounds, and exclusion.
export type Frame = {unit: FrameUnit, start: FrameBound, end: FrameBound, exclude: FrameExclude}

## The window function a call computes. Aggregate carries the case-insensitive aggregate name understood by fn-aggregate.
export enum WindowKind {
  RowNumber, Rank, DenseRank, PercentRank, CumeDist, Ntile, Lag, Lead, FirstValue, LastValue, NthValue, Aggregate(Str),
}

## One window function call. args are zero-based column indices of its argument values, in SQL argument order. collation is the argument collation used by min and max. filter, when present, is the column whose SQL truth decides whether an aggregate call steps on a frame row.
export type WindowCall = {kind: WindowKind, args: List[Int], collation: value.Collation, filter: Int?}

## One window definition plus the columns the operator appends for its arguments. order_by carries each key's column, collation, direction and NULL placement. A null frame selects SQLite's default frame.
export type WindowSpec = {partition_by: List[PartitionKey], order_by: List[sort.SortKey], frame: Frame?}

type Prepared = {partitions: List[PartitionKey], orders: List[sort.SortKey], frame: Frame, calls: List[WindowCall], columns: List[Int], uses_frame: Bool}

type RowLayout = {
  peer_start: List[Int],
  peer_end: List[Int],
  group_index: List[Int],
  group_start: List[Int],
  group_end: List[Int],
}

type BoundRange = {start: Int, end: Int}

pure is_sql_null_or_nan(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true
    value.SqlReal(real_value) => number.real_is_nan(real_value)
    else => false
  }
}

pure full_number_text(data: Bytes) -> value.Value? {
  let scan = number.parse_real_text(data)
  if scan.code <= 0 { return null }
  if scan.code.word_and(2) == 0 {
    let candidate = number.real_to_integer(scan.value)
    if number.real_same_as_integer(scan.value, candidate) {
      return value.SqlInt(candidate)
    }
    let integer_scan = number.parse_integer_text(data)
    if integer_scan.code == 0 {
      return value.SqlInt(integer_scan.value)
    }
  }
  value.SqlReal(scan.value)
}

pure numeric_type(input: value.Value) -> value.Value {
  match input {
    value.SqlText(data) => full_number_text(data) ?? input
    else => input
  }
}

pure nonnegative_integer(item: value.Value) -> Int? {
  let coerced = numeric_type(item)
  match coerced {
    value.SqlInt(integer) => if integer >= 0 { integer } else { null }
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) or real_value < 0.0 { return null }
      let candidate = number.real_to_integer(real_value)
      if number.real_same_as_integer(real_value, candidate) and candidate >= 0 {
        candidate
      } else {
        null
      }
    }
    else => null
  }
}

pure nonnegative_number(item: value.Value) -> value.Value? {
  let coerced = numeric_type(item)
  match coerced {
    value.SqlInt(integer) => if integer >= 0 { coerced } else { null }
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) or real_value < 0.0 { null } else { coerced }
    }
    else => null
  }
}

pure lag_offset(item: value.Value) -> Int? {
  let coerced = numeric_type(item)
  match coerced {
    value.SqlInt(integer) => integer
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return null }
      let candidate = number.real_to_integer(real_value)
      if number.real_same_as_integer(real_value, candidate) { candidate } else { null }
    }
    value.SqlText(data) => number.parse_integer_text(data).value
    value.SqlBlob(data) => number.parse_integer_text(data).value
    value.SqlNull => null
  }
}

pure int64_value(item: value.Value) -> Int {
  match item {
    value.SqlNull => 0
    value.SqlInt(integer) => integer
    value.SqlReal(real_value) => number.real_to_integer(real_value)
    value.SqlText(data) => number.parse_integer_text(data).value
    value.SqlBlob(data) => number.parse_integer_text(data).value
  }
}

pure unsupported_frame() -> failure.DbError {
  failure.DbError.Sql(message: "unsupported frame specification")
}

pure wrong_arguments(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"wrong number of arguments to function {name}()")
}

pure offset_error(side: Str, unit: FrameUnit) -> failure.DbError {
  let word = match unit {
    Range => "number"
    else => "integer"
  }
  failure.DbError.Sql(message: f"frame {side} offset must be a non-negative {word}")
}

pure start_window_aggregate(name: Str, arg_count: Int) -> Result[aggregate.AggregateState, failure.DbError] {
  match aggregate.start(name, arg_count) {
    Err(error_value) => Err(error_value),
    Ok(state) => {
      if state != null {
        Ok(state)
      } else {
        let key = name.lower()
        if (key == "min" or key == "max") and arg_count >= 2 {
          Err(failure.DbError.Sql(message: f"{key}() may not be used as a window function"))
        } else {
          Err(failure.DbError.Sql(message: f"no such function: {name}"))
        }
      }
    }
  }
}

pure require_arity(name: Str, argc: Int, low: Int, high: Int) -> Result[Unit, failure.DbError] {
  if argc < low or argc > high {
    return Err(wrong_arguments(name))
  }
  Ok(())
}

pure check_call(call: WindowCall) -> Result[Unit, failure.DbError] {
  match call.kind {
    Aggregate(_) => (),
    else => {
      if call.filter != null {
        return Err(failure.DbError.Sql(message: "FILTER clause may only be used with aggregate window functions"))
      }
    }
  }
  let argc = call.args.len()
  match call.kind {
    RowNumber => require_arity("row_number", argc, 0, 0),
    Rank => require_arity("rank", argc, 0, 0),
    DenseRank => require_arity("dense_rank", argc, 0, 0),
    PercentRank => require_arity("percent_rank", argc, 0, 0),
    CumeDist => require_arity("cume_dist", argc, 0, 0),
    Ntile => require_arity("ntile", argc, 1, 1),
    Lag => require_arity("lag", argc, 1, 3),
    Lead => require_arity("lead", argc, 1, 3),
    FirstValue => require_arity("first_value", argc, 1, 1),
    LastValue => require_arity("last_value", argc, 1, 1),
    NthValue => require_arity("nth_value", argc, 2, 2),
    Aggregate(name) => {
      let _ = start_window_aggregate(name, argc)?
      Ok(())
    }
  }
}

pure bound_rank(bound: FrameBound) -> Int {
  match bound {
    UnboundedPreceding => 0
    Preceding(_) => 1
    CurrentRow => 2
    Following(_) => 3
    UnboundedFollowing => 4
  }
}

pure bound_has_offset(bound: FrameBound) -> Bool {
  match bound {
    Preceding(_) => true
    Following(_) => true
    else => false
  }
}

pure normalize_offset_value(raw: value.Value, unit: FrameUnit, side: Str) -> Result[value.Value, failure.DbError] {
  match unit {
    Range => {
      let converted = nonnegative_number(raw)
      if converted == null {
        Err(offset_error(side, unit))
      } else {
        Ok(converted ?? value.SqlNull)
      }
    }
    else => {
      let converted = nonnegative_integer(raw)
      if converted == null {
        Err(offset_error(side, unit))
      } else {
        Ok(value.SqlInt(converted ?? 0))
      }
    }
  }
}

pure normalize_bound(bound: FrameBound, unit: FrameUnit, side: Str) -> Result[FrameBound, failure.DbError] {
  match bound {
    Preceding(raw) => Ok(Preceding(normalize_offset_value(raw, unit, side)?)),
    Following(raw) => Ok(Following(normalize_offset_value(raw, unit, side)?)),
    else => Ok(bound)
  }
}

pure resolve_frame(frame: Frame?, orders: List[sort.SortKey]) -> Result[Frame, failure.DbError] {
  let default_frame = Frame(
    unit: Range,
    start: UnboundedPreceding,
    end: if orders.len() > 0 { CurrentRow } else { UnboundedFollowing },
    exclude: ExcludeNoOthers,
  )
  let chosen = frame ?? default_frame
  match chosen.start {
    UnboundedFollowing => return Err(unsupported_frame()),
    else => ()
  }
  match chosen.end {
    UnboundedPreceding => return Err(unsupported_frame()),
    else => ()
  }
  if bound_rank(chosen.start) > bound_rank(chosen.end) {
    return Err(unsupported_frame())
  }
  match chosen.unit {
    Range => {
      if bound_has_offset(chosen.start) or bound_has_offset(chosen.end) {
        if orders.len() != 1 {
          return Err(failure.DbError.Sql(message: "RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression"))
        }
      }
    }
    else => ()
  }
  Ok(chosen)
}

pure normalize_frame_offsets(frame: Frame) -> Result[Frame, failure.DbError] {
  let start = normalize_bound(frame.start, frame.unit, "starting")?
  let end = normalize_bound(frame.end, frame.unit, "ending")?
  Ok(Frame(unit: frame.unit, start: start, end: end, exclude: frame.exclude))
}

pure call_uses_frame(kind: WindowKind) -> Bool {
  match kind {
    Aggregate(_) => true
    FirstValue => true
    LastValue => true
    NthValue => true
    else => false
  }
}

pure prepare(spec: WindowSpec, calls: List[WindowCall]) -> Result[Prepared, failure.DbError] {
  var columns: List[Int] = []
  for key in spec.partition_by {
    if key.column < 0 {
      return Err(failure.DbError.Mismatch(message: f"window column {key.column} cannot be negative"))
    }
    columns += [key.column]
  }
  for key in spec.order_by {
    if key.column < 0 {
      return Err(failure.DbError.Mismatch(message: f"window column {key.column} cannot be negative"))
    }
    columns += [key.column]
  }
  for call in calls {
    let _ = check_call(call)?
    for column in call.args {
      if column < 0 {
        return Err(failure.DbError.Mismatch(message: f"window column {column} cannot be negative"))
      }
      columns += [column]
    }
    if call.filter != null {
      let filter_column = call.filter ?? 0
      if filter_column < 0 {
        return Err(failure.DbError.Mismatch(message: f"window column {filter_column} cannot be negative"))
      }
      columns += [filter_column]
    }
  }
  let frame = resolve_frame(spec.frame, spec.order_by)?
  var uses_frame = false
  for call in calls {
    if call_uses_frame(call.kind) {
      uses_frame = true
    }
  }
  Ok(Prepared(partitions: spec.partition_by, orders: spec.order_by, frame: frame, calls: calls, columns: columns, uses_frame: uses_frame))
}

pure check_row_width(row: List[value.Value], columns: List[Int]) -> Result[Unit, failure.DbError] {
  var index = 0
  while index < columns.len() {
    let column = columns[index]
    if column < 0 or column >= row.len() {
      return Err(failure.DbError.Mismatch(message: f"window column {column} is outside a row of {row.len()} values"))
    }
    index += 1
  }
  Ok(())
}

pure check_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"window would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

pure same_partition(left: List[value.Value], right: List[value.Value], keys: List[PartitionKey]) -> Bool {
  var index = 0
  while index < keys.len() {
    let key = keys[index]
    if compare.compare_values(left[key.column], right[key.column], key.collation) != 0 {
      return false
    }
    index += 1
  }
  true
}

pure rows_peer(left: List[value.Value], right: List[value.Value], keys: List[sort.SortKey]) -> Bool {
  var index = 0
  while index < keys.len() {
    let key = keys[index]
    if compare.compare_values(left[key.column], right[key.column], key.collation) != 0 {
      return false
    }
    index += 1
  }
  true
}

pure build_layout(rows: List[List[value.Value]], orders: List[sort.SortKey]) -> RowLayout {
  var peer_start: List[Int] = []
  var peer_end: List[Int] = []
  var group_index: List[Int] = []
  var group_start: List[Int] = []
  var group_end: List[Int] = []
  let total = rows.len()
  var i = 0
  while i < total {
    var j = i + 1
    while j < total and rows_peer(rows[i], rows[j], orders) { j += 1 }
    let group = group_start.len()
    group_start += [i]
    group_end += [j - 1]
    var k = i
    while k < j {
      peer_start += [i]
      peer_end += [j - 1]
      group_index += [group]
      k += 1
    }
    i = j
  }
  RowLayout(peer_start: peer_start, peer_end: peer_end, group_index: group_index, group_start: group_start, group_end: group_end)
}

pure compare_order_value(left: value.Value, right: value.Value, key: sort.SortKey) -> Int {
  let left_null = is_sql_null_or_nan(left)
  let right_null = is_sql_null_or_nan(right)
  if left_null or right_null {
    if left_null and right_null {
      return 0
    }
    let nulls_first = match key.nulls {
      sort.NullsFirst => true
      sort.NullsLast => false
    }
    if left_null {
      if nulls_first { return -1 }
      return 1
    }
    if nulls_first { return 1 }
    return -1
  }
  let order = compare.compare_values(left, right, key.collation)
  if order == 0 {
    return 0
  }
  let signed = if order < 0 { -1 } else { 1 }
  match key.direction {
    sort.Ascending => signed
    sort.Descending => 0 - signed
  }
}

pure range_threshold_value(current: value.Value, offset: value.Value, preceding: Bool, key: sort.SortKey) -> value.Value {
  let numeric = match current {
    value.SqlInt(_) => true
    value.SqlReal(real_value) => !number.real_is_nan(real_value)
    else => false
  }
  if !numeric { return current }
  let ascending = match key.direction {
    sort.Ascending => true
    sort.Descending => false
  }
  let add_offset = if preceding { !ascending } else { ascending }
  if add_offset {
    arithmetic.add(current, offset)
  } else {
    arithmetic.subtract(current, offset)
  }
}

pure range_first_ge(rows: List[List[value.Value]], key: sort.SortKey, threshold: value.Value) -> Int {
  var low = 0
  var high = rows.len()
  while low < high {
    let middle = (low + high) / 2
    if compare_order_value(rows[middle][key.column], threshold, key) >= 0 {
      high = middle
    } else {
      low = middle + 1
    }
  }
  low
}

pure range_last_le(rows: List[List[value.Value]], key: sort.SortKey, threshold: value.Value) -> Int {
  var low = 0
  var high = rows.len()
  while low < high {
    let middle = (low + high) / 2
    if compare_order_value(rows[middle][key.column], threshold, key) <= 0 {
      low = middle + 1
    } else {
      high = middle
    }
  }
  low - 1
}

pure int_offset(bound: FrameBound) -> Int {
  match bound {
    Preceding(offset) => match offset {
      value.SqlInt(integer) => integer
      else => 0
    }
    Following(offset) => match offset {
      value.SqlInt(integer) => integer
      else => 0
    }
    else => 0
  }
}

pure rows_start(i: Int, total: Int, bound: FrameBound) -> Int {
  match bound {
    UnboundedPreceding => 0
    CurrentRow => i
    Preceding(offset) => {
      let count = int_offset(Preceding(offset))
      if count >= i { 0 } else { i - count }
    }
    Following(offset) => {
      let count = int_offset(Following(offset))
      if count >= total - i { total } else { i + count }
    }
    UnboundedFollowing => total
  }
}

pure rows_end(i: Int, total: Int, bound: FrameBound) -> Int {
  match bound {
    UnboundedFollowing => total - 1
    CurrentRow => i
    Preceding(offset) => {
      let count = int_offset(Preceding(offset))
      if count > i { -1 } else { i - count }
    }
    Following(offset) => {
      let count = int_offset(Following(offset))
      if count >= total - 1 - i { total - 1 } else { i + count }
    }
    UnboundedPreceding => -1
  }
}

pure groups_start(i: Int, total: Int, bound: FrameBound, layout: RowLayout) -> Int {
  match bound {
    UnboundedPreceding => 0
    CurrentRow => layout.peer_start[i]
    Preceding(offset) => {
      let count = int_offset(Preceding(offset))
      let group = layout.group_index[i]
      if count >= group { 0 } else { layout.group_start[group - count] }
    }
    Following(offset) => {
      let count = int_offset(Following(offset))
      let group = layout.group_index[i]
      let groups = layout.group_start.len()
      if count >= groups - group { total } else { layout.group_start[group + count] }
    }
    UnboundedFollowing => total
  }
}

pure groups_end(i: Int, total: Int, bound: FrameBound, layout: RowLayout) -> Int {
  match bound {
    UnboundedFollowing => total - 1
    CurrentRow => layout.peer_end[i]
    Preceding(offset) => {
      let count = int_offset(Preceding(offset))
      let group = layout.group_index[i]
      if count > group { -1 } else { layout.group_end[group - count] }
    }
    Following(offset) => {
      let count = int_offset(Following(offset))
      let group = layout.group_index[i]
      let groups = layout.group_start.len()
      if count >= groups - 1 - group { total - 1 } else { layout.group_end[group + count] }
    }
    UnboundedPreceding => -1
  }
}

pure range_start(i: Int, total: Int, rows: List[List[value.Value]], orders: List[sort.SortKey], bound: FrameBound, layout: RowLayout) -> Int {
  match bound {
    UnboundedPreceding => 0
    CurrentRow => layout.peer_start[i]
    Preceding(offset) => {
      let key = orders[0]
      let threshold = range_threshold_value(rows[i][key.column], offset, true, key)
      range_first_ge(rows, key, threshold)
    }
    Following(offset) => {
      let key = orders[0]
      let threshold = range_threshold_value(rows[i][key.column], offset, false, key)
      range_first_ge(rows, key, threshold)
    }
    UnboundedFollowing => total
  }
}

pure range_end(i: Int, total: Int, rows: List[List[value.Value]], orders: List[sort.SortKey], bound: FrameBound, layout: RowLayout) -> Int {
  match bound {
    UnboundedFollowing => total - 1
    CurrentRow => layout.peer_end[i]
    Preceding(offset) => {
      let key = orders[0]
      let threshold = range_threshold_value(rows[i][key.column], offset, true, key)
      range_last_le(rows, key, threshold)
    }
    Following(offset) => {
      let key = orders[0]
      let threshold = range_threshold_value(rows[i][key.column], offset, false, key)
      range_last_le(rows, key, threshold)
    }
    UnboundedPreceding => -1
  }
}

pure frame_bounds(i: Int, total: Int, rows: List[List[value.Value]], prepared: Prepared, layout: RowLayout) -> BoundRange {
  let frame = prepared.frame
  match frame.unit {
    Rows => BoundRange(
      start: rows_start(i, total, frame.start),
      end: rows_end(i, total, frame.end),
    )
    Groups => BoundRange(
      start: groups_start(i, total, frame.start, layout),
      end: groups_end(i, total, frame.end, layout),
    )
    Range => BoundRange(
      start: range_start(i, total, rows, prepared.orders, frame.start, layout),
      end: range_end(i, total, rows, prepared.orders, frame.end, layout),
    )
  }
}

pure frame_keeps(exclude: FrameExclude, target: Int, current: Int, layout: RowLayout) -> Bool {
  match exclude {
    ExcludeNoOthers => true
    ExcludeCurrentRow => target != current
    ExcludeGroup => {
      if target >= layout.peer_start[current] and target <= layout.peer_end[current] {
        false
      } else {
        true
      }
    }
    ExcludeTies => {
      if target == current {
        true
      } else if target >= layout.peer_start[current] and target <= layout.peer_end[current] {
        false
      } else {
        true
      }
    }
  }
}

pure frame_indices(i: Int, total: Int, rows: List[List[value.Value]], prepared: Prepared, layout: RowLayout) -> List[Int] {
  let bounds = frame_bounds(i, total, rows, prepared, layout)
  if bounds.start > bounds.end {
    return []
  }
  var out: List[Int] = []
  var target = bounds.start
  while target <= bounds.end {
    if frame_keeps(prepared.frame.exclude, target, i, layout) {
      out += [target]
    }
    target += 1
  }
  out
}

pure ntile_bucket(index: Int, total: Int, buckets: Int) -> Int {
  let base = total / buckets
  let extra = total % buckets
  if base == 0 {
    return index + 1
  }
  let large_rows = extra * (base + 1)
  if index < large_rows {
    index / (base + 1) + 1
  } else {
    extra + (index - large_rows) / base + 1
  }
}

pure lag_value(call: WindowCall, i: Int, total: Int, rows: List[List[value.Value]], is_lag: Bool) -> Result[value.Value, failure.DbError] {
  let value_column = call.args[0]
  let offset_item = if call.args.len() >= 2 { rows[i][call.args[1]] } else { value.SqlInt(1) }
  let default_item = if call.args.len() == 3 { rows[i][call.args[2]] } else { value.SqlNull }
  let converted = lag_offset(offset_item)
  if converted == null {
    return Ok(default_item)
  }
  let offset = converted ?? 0
  if is_lag {
    if offset >= 0 {
      if offset > i { return Ok(default_item) }
      return Ok(rows[i - offset][value_column])
    }
    if offset == -1 {
      if i + 1 >= total { return Ok(default_item) }
      return Ok(rows[i + 1][value_column])
    }
    return Ok(default_item)
  }
  if offset >= 0 {
    if offset >= total - i { return Ok(default_item) }
    return Ok(rows[i + offset][value_column])
  }
  if offset < 0 - i { return Ok(default_item) }
  Ok(rows[i + offset][value_column])
}

pure evaluate_aggregate(call: WindowCall, name: Str, frame: List[Int], rows: List[List[value.Value]]) -> Result[value.Value, failure.DbError] {
  var state = start_window_aggregate(name, call.args.len())?
  var index = 0
  while index < frame.len() {
    let row = rows[frame[index]]
    var include = true
    if call.filter != null {
      let filter_column = call.filter ?? 0
      include = match arithmetic.truth_of(row[filter_column]) {
        value.IsTrue => true
        else => false
      }
    }
    if include {
      var operands: List[relation.Operand] = []
      for column in call.args {
        operands += [relation.Operand(value: row[column], affinity: value.NoAffinity, collation: call.collation, explicit: false, json: false)]
      }
      state = aggregate.step(state, operands)?
    }
    index += 1
  }
  aggregate.finish(state)
}

pure call_value(call: WindowCall, i: Int, total: Int, rows: List[List[value.Value]], frame: List[Int], layout: RowLayout) -> Result[value.Value, failure.DbError] {
  match call.kind {
    RowNumber => Ok(value.SqlInt(i + 1)),
    Rank => Ok(value.SqlInt(layout.peer_start[i] + 1)),
    DenseRank => Ok(value.SqlInt(layout.group_index[i] + 1)),
    PercentRank => {
      if total <= 1 {
        Ok(value.SqlReal(0.0))
      } else {
        Ok(value.SqlReal(layout.peer_start[i].float() / (total - 1).float()))
      }
    }
    CumeDist => Ok(value.SqlReal((layout.peer_end[i] + 1).float() / total.float())),
    Ntile => {
      let buckets = int64_value(rows[0][call.args[0]])
      if buckets <= 0 {
        return Err(failure.DbError.Sql(message: "argument of ntile must be a positive integer"))
      }
      Ok(value.SqlInt(ntile_bucket(i, total, buckets)))
    }
    Lag => lag_value(call, i, total, rows, true),
    Lead => lag_value(call, i, total, rows, false),
    FirstValue => {
      if frame.len() == 0 {
        Ok(value.SqlNull)
      } else {
        Ok(rows[frame[0]][call.args[0]])
      }
    }
    LastValue => {
      if frame.len() == 0 {
        Ok(value.SqlNull)
      } else {
        let last = frame[frame.len() - 1]
        Ok(rows[last][call.args[0]])
      }
    }
    NthValue => {
      let converted = nonnegative_integer(rows[i][call.args[1]])
      if converted == null {
        return Err(failure.DbError.Sql(message: "second argument to nth_value must be a positive integer"))
      }
      let position = converted ?? 0
      if position <= 0 {
        return Err(failure.DbError.Sql(message: "second argument to nth_value must be a positive integer"))
      }
      if position > frame.len() {
        return Ok(value.SqlNull)
      }
      let target = frame[position - 1]
      Ok(rows[target][call.args[0]])
    }
    Aggregate(name) => evaluate_aggregate(call, name, frame, rows),
  }
}

pure compute_partition(rows: List[List[value.Value]], prepared: Prepared) -> Result[List[List[value.Value]], failure.DbError] {
  let total = rows.len()
  if total == 0 {
    return Ok([])
  }
  let layout = build_layout(rows, prepared.orders)
  var active = prepared
  if prepared.uses_frame {
    let resolved = normalize_frame_offsets(prepared.frame)?
    active = Prepared(partitions: prepared.partitions, orders: prepared.orders, frame: resolved, calls: prepared.calls, columns: prepared.columns, uses_frame: true)
  }
  var out: List[List[value.Value]] = []
  var i = 0
  while i < total {
    let frame = if prepared.uses_frame { frame_indices(i, total, rows, active, layout) } else { [] }
    var results: List[value.Value] = []
    for call in prepared.calls {
      results += [call_value(call, i, total, rows, frame, layout)?]
    }
    out += [rows[i] + results]
    i += 1
  }
  Ok(out)
}

## Computes every call over the sorted input stream, yielding each input row followed by one result per call. Rows must arrive sorted by partition_by and then order_by; one partition is held at a time, failing with ResourceLimit when it would exceed limits.sort_rows. Invalid window definitions fail before the first row is read. Frame offsets are validated only when a call reads its frame and rows exist, while row-dependent argument errors fail while computing their partition.
export stream window(rows: Stream[List[value.Value]], spec: WindowSpec, calls: List[WindowCall], limits: transaction.Limits) -> Stream[List[value.Value]] {
  let prepared = prepare(spec, calls)?
  var partition: List[List[value.Value]] = []
  for row in rows {
    let _width = check_row_width(row, prepared.columns)?
    if partition.len() == 0 {
      let _capacity = check_capacity(0, limits)?
      partition = [row]
    } else if same_partition(partition[0], row, prepared.partitions) {
      let _capacity = check_capacity(partition.len(), limits)?
      partition += [row]
    } else {
      let computed = compute_partition(partition, prepared)?
      for computed_row in computed {
        yield computed_row
      }
      let _capacity = check_capacity(0, limits)?
      partition = [row]
    }
  }
  if partition.len() > 0 {
    let computed = compute_partition(partition, prepared)?
    for computed_row in computed {
      yield computed_row
    }
  }
}
