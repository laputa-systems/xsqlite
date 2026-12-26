##! Read-only database integrity walk. integrity_check, quick_check and foreign_key_check read every b-tree page, overflow page and freelist page at most once, validate cell bounds, key order, NOT NULL, CHECK, UNIQUE and index entries against table rows, and report "ok" or a list of problems. Unsupported objects and unsupported CHECK expressions fail closed with Unsupported.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as page
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.rel.value.compare
use src.sql.parser
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.codec.varint
use src.storage.tree.index
use src.storage.tree.payload
use src.storage.tree.source
use src.storage.tree.table
use src.storage.tree.types as tree

type TableBounds = {has_lo: Bool, lo: Int, has_hi: Bool, hi: Int}
type IndexBounds = {has_lo: Bool, lo: List[value.Value], has_hi: Bool, hi: List[value.Value]}
type Entry = {key: Str, rowid: Int?}
type RawEntry = {key: Int, payload: Bytes, all_null: Bool}
type RawScan = {visited: Map[Str], rows: List[RawEntry]}
type AutoRow = {root: Int, tbl_name: Str}
type AutoDef = {name: Str, keys: List[schema.IndexKey], unique: Bool, root: Int, need_row: Bool}
type PendingTable = {name: Str, root_page: Int, columns: List[schema.Column], body: ast.TableBody, rowid_alias: Int?, sql: Str, autos: List[AutoDef]}
type PendingExplicit = {name: Str, tbl_name: Str, root_page: Int, unique: Bool, keys: List[schema.IndexKey], sql: Str}
enum ScopedTarget { ScopedTable(schema.Table), ScopedView }

pure to_db_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Mismatch {message} => failure.DbError.Mismatch(message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    failure.DbError.Range {message} => failure.DbError.Range(message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified integrity error")
  }
}

pure with_problem(state: Map[Str], message: Str) -> Map[Str] {
  var next = state
  next["p" + message] = "1"
  next
}

pure with_visit(state: Map[Str], page_number: Int) -> Map[Str] {
  var next = state
  next[f"v{page_number}"] = "1"
  next
}

pure ascii_lower(text: Str) -> Str {
  let n = text.byte_len()
  var out: List[Int] = []
  for i in range(n) {
    let b = text.byte_at(i) ?? 0
    if b >= 65 and b <= 90 {
      out += [b + 32]
    } else {
      out += [b]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text
  }
}

pure same_text(left: Str, right: Str) -> Bool {
  ascii_lower(left) == ascii_lower(right)
}

proc claim_page(state: Map[Str], page_number: Int, page_count: Int) -> Result[Map[Str], Error] {
  if page_number < 1 or page_number > page_count {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is outside 1..{page_count}"))
  }
  let key = f"v{page_number}"
  match state.get(key) {
    Ok(_) => Err(failure.DbError.Corrupt(page: page_number, message: f"2nd reference to page {page_number}")),
    Err(_) => Ok(with_visit(state, page_number))
  }
}

proc claim_overflow(state: Map[Str], snapshot: page.Snapshot, page_count: Int, first: Int?) -> Result[Map[Str], Error] {
  var current = first ?? 0
  var current_state = state
  var steps = 0
  while current != 0 {
    steps += 1
    if steps > page_count {
      return Err(failure.DbError.Corrupt(page: current, message: "overflow chain exceeds the page count"))
    }
    current_state = claim_page(current_state, current, page_count)?
    let image = source.read_page(snapshot, current)?
    let overflow = pagecodec.decode_overflow_page(image, current, snapshot.format.usable_size)?
    current = overflow.next_page
  }
  Ok(current_state)
}

pure table_root_bounds() -> TableBounds {
  TableBounds(has_lo: false, lo: 0, has_hi: false, hi: 0)
}

pure index_root_bounds() -> IndexBounds {
  IndexBounds(has_lo: false, lo: [], has_hi: false, hi: [])
}

proc walk_table(state: Map[Str], snapshot: page.Snapshot, page_count: Int, max_payload: Int, page_number: Int, bounds: TableBounds, depth: Int) -> Result[Map[Str], Error] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"table tree depth {depth} exceeds {tree.max_depth()}"))
  }
  var current_state = claim_page(state, page_number, page_count)?
  let image = source.read_page(snapshot, page_number)?
  let decoded = pagecodec.decode(image, page_number, snapshot.format.usable_size)?
  match decoded.kind {
    pagecodec.LeafTable => {
      var has_prev = false
      var prev = 0
      for cell in decoded.cells {
        match cell {
          pagecodec.TableLeaf(c) => {
            if has_prev and c.rowid <= prev {
              return Err(failure.DbError.Corrupt(page: page_number, message: "table leaf rowids are not strictly increasing"))
            }
            if bounds.has_lo and c.rowid <= bounds.lo {
              return Err(failure.DbError.Corrupt(page: page_number, message: f"rowid {c.rowid} is below parent lower bound {bounds.lo}"))
            }
            if bounds.has_hi and c.rowid > bounds.hi {
              return Err(failure.DbError.Corrupt(page: page_number, message: f"rowid {c.rowid} is above parent upper bound {bounds.hi}"))
            }
            let _ = payload.assemble_payload(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            current_state = claim_overflow(current_state, snapshot, page_count, c.overflow_page)?
            prev = c.rowid
            has_prev = true
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected cell on a table leaf page")) }
        }
      }
      Ok(current_state)
    }
    pagecodec.InteriorTable => {
      var has_prev = false
      var prev = 0
      let count = decoded.cells.len()
      for i in range(count) {
        match decoded.cells[i] {
          pagecodec.TableInterior(c) => {
            if has_prev and c.key <= prev {
              return Err(failure.DbError.Corrupt(page: page_number, message: "table interior keys are not strictly increasing"))
            }
            if bounds.has_lo and c.key <= bounds.lo {
              return Err(failure.DbError.Corrupt(page: page_number, message: f"interior key {c.key} is below parent lower bound {bounds.lo}"))
            }
            if bounds.has_hi and c.key > bounds.hi {
              return Err(failure.DbError.Corrupt(page: page_number, message: f"interior key {c.key} is above parent upper bound {bounds.hi}"))
            }
            var cb_has_lo = bounds.has_lo
            var cb_lo = bounds.lo
            if i > 0 {
              match decoded.cells[i - 1] {
                pagecodec.TableInterior(previous) => {
                  cb_has_lo = true
                  cb_lo = previous.key
                }
                else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected cell on a table interior page")) }
              }
            }
            current_state = walk_table(current_state, snapshot, page_count, max_payload, c.left_child, TableBounds(has_lo: cb_has_lo, lo: cb_lo, has_hi: true, hi: c.key), depth + 1)?
            prev = c.key
            has_prev = true
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected cell on a table interior page")) }
        }
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "interior table page has no right child"))
      }
      var rb_has_lo = bounds.has_lo
      var rb_lo = bounds.lo
      if count > 0 {
        match decoded.cells[count - 1] {
          pagecodec.TableInterior(last) => {
            rb_has_lo = true
            rb_lo = last.key
          }
          else => {}
        }
      }
      walk_table(current_state, snapshot, page_count, max_payload, right, TableBounds(has_lo: rb_has_lo, lo: rb_lo, has_hi: bounds.has_hi, hi: bounds.hi), depth + 1)
    }
    else => Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not a table b-tree page"))
  }
}

proc index_record(snapshot: page.Snapshot, page_number: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?, max_payload: Int, keys: List[ordering.KeyPart]) -> Result[List[value.Value], Error] {
  let full = payload.assemble_payload(snapshot, page_number, payload_size, local_payload, overflow_page, max_payload)?
  let values = match record.decode(full) {
    Ok(decoded) => decoded,
    Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: page_number, message: message)) },
    Err(error) => { return Err(error) }
  }
  if values.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
  }
  Ok(values)
}

proc validate_index_sequence(records: List[List[value.Value]], keys: List[ordering.KeyPart], bounds: IndexBounds, page_number: Int) -> Result[Unit, Error] {
  for i in range(records.len()) {
    if i > 0 {
      let order = match ordering.compare_index(records[i - 1], records[i], keys, keys.len()) {
        Ok(found) => found,
        Err(_) => { return Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts")) }
      }
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are not strictly increasing"))
      }
    }
  }
  if records.len() > 0 {
    if bounds.has_lo {
      let order = match ordering.compare_index(records[0], bounds.lo, keys, keys.len()) {
        Ok(found) => found,
        Err(_) => { return Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts")) }
      }
      if order <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or below the parent lower bound"))
      }
    }
    if bounds.has_hi {
      let order = match ordering.compare_index(records[records.len() - 1], bounds.hi, keys, keys.len()) {
        Ok(found) => found,
        Err(_) => { return Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts")) }
      }
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or above the parent upper bound"))
      }
    }
  }
  Ok(())
}

proc walk_index(state: Map[Str], snapshot: page.Snapshot, page_count: Int, max_payload: Int, keys: List[ordering.KeyPart], page_number: Int, bounds: IndexBounds, ordered: Bool, depth: Int) -> Result[Map[Str], Error] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index tree depth {depth} exceeds {tree.max_depth()}"))
  }
  var current_state = claim_page(state, page_number, page_count)?
  let image = source.read_page(snapshot, page_number)?
  let decoded = pagecodec.decode(image, page_number, snapshot.format.usable_size)?
  match decoded.kind {
    pagecodec.LeafIndex => {
      var records: List[List[value.Value]] = []
      for cell in decoded.cells {
        match cell {
          pagecodec.IndexLeaf(c) => {
            if ordered {
              records += [index_record(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload, keys)?]
            }
            current_state = claim_overflow(current_state, snapshot, page_count, c.overflow_page)?
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected cell on an index leaf page")) }
        }
      }
      if ordered {
        validate_index_sequence(records, keys, bounds, page_number)?
      }
      Ok(current_state)
    }
    pagecodec.InteriorIndex => {
      var records: List[List[value.Value]] = []
      for cell in decoded.cells {
        match cell {
          pagecodec.IndexInterior(c) => {
            if ordered {
              records += [index_record(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload, keys)?]
            }
            current_state = claim_overflow(current_state, snapshot, page_count, c.overflow_page)?
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected cell on an index interior page")) }
        }
      }
      if ordered {
        validate_index_sequence(records, keys, bounds, page_number)?
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has no right child"))
      }
      let count = decoded.cells.len()
      for i in range(count) {
        match decoded.cells[i] {
          pagecodec.IndexInterior(c) => {
            var child_bounds = IndexBounds(has_lo: false, lo: [], has_hi: false, hi: [])
            if ordered {
              var cb_has_lo = bounds.has_lo
              var cb_lo = bounds.lo
              var cb_has_hi = bounds.has_hi
              var cb_hi = bounds.hi
              if i > 0 {
                cb_has_lo = true
                cb_lo = records[i - 1]
              }
              cb_has_hi = true
              cb_hi = records[i]
              child_bounds = IndexBounds(has_lo: cb_has_lo, lo: cb_lo, has_hi: cb_has_hi, hi: cb_hi)
            }
            current_state = walk_index(current_state, snapshot, page_count, max_payload, keys, c.left_child, child_bounds, ordered, depth + 1)?
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected cell on an index interior page")) }
        }
      }
      var right_bounds = IndexBounds(has_lo: false, lo: [], has_hi: false, hi: [])
      if ordered {
        var rb_has_lo = bounds.has_lo
        var rb_lo = bounds.lo
        if count > 0 {
          rb_has_lo = true
          rb_lo = records[count - 1]
        }
        right_bounds = IndexBounds(has_lo: rb_has_lo, lo: rb_lo, has_hi: bounds.has_hi, hi: bounds.hi)
      }
      current_state = walk_index(current_state, snapshot, page_count, max_payload, keys, right, right_bounds, ordered, depth + 1)?
      Ok(current_state)
    }
    else => Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not an index b-tree page"))
  }
}

proc check_freelist(state: Map[Str], snapshot: page.Snapshot, freelist_trunk: Int, freelist_pages: Int, page_count: Int) -> Result[Map[Str], Error] {
  if freelist_pages == 0 and freelist_trunk == 0 {
    return Ok(state)
  }
  var current_state = state
  var trunk = freelist_trunk
  var counted = 0
  while trunk != 0 {
    if trunk < 2 or trunk > page_count {
      return Err(failure.DbError.Corrupt(page: trunk, message: f"Freelist: invalid page number {trunk}"))
    }
    current_state = claim_page(current_state, trunk, page_count)?
    counted += 1
    let image = source.read_page(snapshot, trunk)?
    let decoded = pagecodec.decode_freelist_trunk(image, trunk, snapshot.format.usable_size)?
    for leaf in decoded.leaves {
      if leaf < 2 or leaf > page_count {
        return Err(failure.DbError.Corrupt(page: leaf, message: f"Freelist: invalid page number {leaf}"))
      }
      current_state = claim_page(current_state, leaf, page_count)?
      counted += 1
    }
    trunk = decoded.next_trunk
  }
  if counted != freelist_pages {
    return Err(failure.DbError.Corrupt(page: 1, message: f"Freelist: size is {counted} but should be {freelist_pages}"))
  }
  Ok(current_state)
}

pure truth_value(truth: value.Truth) -> value.Value {
  match truth {
    value.IsTrue => value.SqlInt(1),
    value.IsFalse => value.SqlInt(0),
    value.IsUnknown => value.SqlNull
  }
}

pure column_index(resolved: schema.Table, name: Str, qualifier: Str?) -> Result[Int, Error] {
  if qualifier != null {
    let qual = qualifier ?? ""
    if qual.byte_len() > 0 and !same_text(qual, resolved.name) {
      return Err(failure.DbError.Unsupported(feature: "check expression", message: f"column qualifier {qual} is not this table"))
    }
  }
  for i in range(resolved.columns.len()) {
    if same_text(resolved.columns[i].definition.name, name) {
      return Ok(i)
    }
  }
  Err(failure.DbError.Unsupported(feature: "check expression", message: f"unknown column {name} in CHECK on {resolved.name}"))
}

proc eval_expr(expr: ast.Expr, resolved: schema.Table, row: List[value.Value]) -> Result[value.Value, Error] {
  match expr {
    ast.Literal(item) => Ok(item),
    ast.Boolean(flag) => Ok(if flag { value.SqlInt(1) } else { value.SqlInt(0) }),
    ast.Column(reference) => {
      let position = column_index(resolved, reference.name, reference.table)?
      Ok(row[position])
    }
    ast.Unary(op, inner) => {
      let item = eval_expr(inner, resolved, row)?
      match op {
        ast.Negate => Ok(arithmetic.negate(item)),
        ast.Identity => Ok(item),
        ast.BitNot => Ok(arithmetic.bit_not(item)),
        ast.LogicalNot => Ok(truth_value(arithmetic.not_truth(arithmetic.truth_of(item)))),
        ast.IsNullTest => Ok(if item is value.SqlNull { value.SqlInt(1) } else { value.SqlInt(0) }),
        ast.NotNullTest => Ok(if item is value.SqlNull { value.SqlInt(0) } else { value.SqlInt(1) })
      }
    }
    ast.Binary(op, left_expr, right_expr) => {
      let left = eval_expr(left_expr, resolved, row)?
      let right = eval_expr(right_expr, resolved, row)?
      match op {
        ast.Less => Ok(truth_value(compare.compare_truth(compare.Less, left, right, value.Binary))),
        ast.LessEqual => Ok(truth_value(compare.compare_truth(compare.LessEqual, left, right, value.Binary))),
        ast.Greater => Ok(truth_value(compare.compare_truth(compare.Greater, left, right, value.Binary))),
        ast.GreaterEqual => Ok(truth_value(compare.compare_truth(compare.GreaterEqual, left, right, value.Binary))),
        ast.Equal => Ok(truth_value(compare.compare_truth(compare.Equal, left, right, value.Binary))),
        ast.NotEqual => Ok(truth_value(compare.compare_truth(compare.NotEqual, left, right, value.Binary))),
        ast.Add => Ok(arithmetic.add(left, right)),
        ast.Subtract => Ok(arithmetic.subtract(left, right)),
        ast.Multiply => Ok(arithmetic.multiply(left, right)),
        ast.Divide => Ok(arithmetic.divide(left, right)),
        ast.Remainder => Ok(arithmetic.remainder(left, right)),
        ast.BitAnd => Ok(arithmetic.bit_and(left, right)),
        ast.BitOr => Ok(arithmetic.bit_or(left, right)),
        ast.ShiftLeft => Ok(arithmetic.shift_left(left, right)),
        ast.ShiftRight => Ok(arithmetic.shift_right(left, right)),
        ast.Concat => Ok(arithmetic.concat(left, right)),
        ast.LogicalAnd => Ok(truth_value(arithmetic.and_truth(arithmetic.truth_of(left), arithmetic.truth_of(right)))),
        ast.LogicalOr => Ok(truth_value(arithmetic.or_truth(arithmetic.truth_of(left), arithmetic.truth_of(right)))),
        ast.Is => {
          if left is value.SqlNull and right is value.SqlNull {
            Ok(value.SqlInt(1))
          } else if left is value.SqlNull or right is value.SqlNull {
            Ok(value.SqlInt(0))
          } else {
            Ok(if compare.compare_values(left, right, value.Binary) == 0 { value.SqlInt(1) } else { value.SqlInt(0) })
          }
        },
        ast.IsNot => {
          let equal: value.Value = if left is value.SqlNull and right is value.SqlNull {
            value.SqlInt(1)
          } else if left is value.SqlNull or right is value.SqlNull {
            value.SqlInt(0)
          } else {
            if compare.compare_values(left, right, value.Binary) == 0 { value.SqlInt(1) } else { value.SqlInt(0) }
          }
          Ok(if arithmetic.truth_of(equal) == value.IsTrue { value.SqlInt(0) } else { value.SqlInt(1) })
        },
        else => Err(failure.DbError.Unsupported(feature: "check expression", message: "binary operator in CHECK is not supported"))
      }
    }
    ast.Between(range) => {
      let subject = eval_expr(range.subject, resolved, row)?
      let low = eval_expr(range.low, resolved, row)?
      let high = eval_expr(range.high, resolved, row)?
      let ge = compare.compare_truth(compare.GreaterEqual, subject, low, value.Binary)
      let le = compare.compare_truth(compare.LessEqual, subject, high, value.Binary)
      let combined = arithmetic.and_truth(ge, le)
      let final = if range.negated { arithmetic.not_truth(combined) } else { combined }
      Ok(truth_value(final))
    }
    ast.In(test) => {
      match test.source {
        ast.InList(items) => {
          let subject = eval_expr(test.subject, resolved, row)?
          if subject is value.SqlNull {
            return Ok(if test.negated { value.SqlNull } else { value.SqlNull })
          }
          var found = false
          var saw_null = false
          for item_expr in items {
            let item = eval_expr(item_expr, resolved, row)?
            if item is value.SqlNull {
              saw_null = true
            } else if compare.compare_values(subject, item, value.Binary) == 0 {
              found = true
            }
          }
          let truth: value.Truth = if found {
            value.IsTrue
          } else if saw_null {
            value.IsUnknown
          } else {
            value.IsFalse
          }
          let final = if test.negated { arithmetic.not_truth(truth) } else { truth }
          Ok(truth_value(final))
        }
        else => Err(failure.DbError.Unsupported(feature: "check expression", message: "subquery IN is not supported in CHECK"))
      }
    }
    ast.Collate(inner, name) => {
      let _ = name
      eval_expr(inner, resolved, row)
    }
    ast.Cast(inner, type_name) => {
      let item = eval_expr(inner, resolved, row)?
      affinity.cast_value(item, bytes.from_text(type_name))
    }
    else => Err(failure.DbError.Unsupported(feature: "check expression", message: "this CHECK expression is not supported"))
  }
}

pure pk_column_positions(resolved: schema.Table) -> List[Int] {
  var positions: List[Int] = []
  if resolved.body.without_rowid {
    for i in range(resolved.columns.len()) {
      if resolved.columns[i].definition.primary_key {
        positions += [i]
      }
    }
    if positions.len() == 0 {
      for constraint in resolved.body.keys {
        if constraint.primary {
          for key in constraint.columns {
            for i in range(resolved.columns.len()) {
              match key.expr {
                ast.Column(reference) => {
                  if same_text(resolved.columns[i].definition.name, reference.name) {
                    positions += [i]
                  }
                }
                else => {}
              }
            }
          }
        }
      }
    }
  } else if resolved.rowid_alias != null {
    positions += [resolved.rowid_alias ?? 0]
  } else {
    for i in range(resolved.columns.len()) {
      if resolved.columns[i].definition.primary_key {
        positions += [i]
      }
    }
    if positions.len() == 0 {
      for constraint in resolved.body.keys {
        if constraint.primary {
          for key in constraint.columns {
            match key.expr {
              ast.Column(reference) => {
                for i in range(resolved.columns.len()) {
                  if same_text(resolved.columns[i].definition.name, reference.name) {
                    positions += [i]
                  }
                }
              }
              else => {}
            }
          }
        }
      }
    }
  }
  positions
}

pure decode_hex(data: Bytes) -> Str {
  data.hex()
}

proc encode_key(values: List[value.Value]) -> Result[Str, Error] {
  let encoded = record.encode(values)?
  Ok(decode_hex(encoded))
}

proc check_row_constraints(state: Map[Str], resolved: schema.Table, row: schema.Row) -> Result[Map[Str], Error] {
  var current_state = state
  let values = row.values
  let pk_positions = pk_column_positions(resolved)
  for j in range(resolved.columns.len()) {
    if resolved.rowid_alias != null and resolved.rowid_alias == j {
      continue
    }
    let col = resolved.columns[j]
    let item = values[j]
    var key_required = col.definition.not_null
    for pk in pk_positions {
      if pk == j and resolved.body.without_rowid {
        key_required = true
      }
    }
    if key_required and item is value.SqlNull {
      current_state = with_problem(current_state, f"NULL value in {resolved.name}.{col.definition.name}")
    }
    let text_violation = match item {
      value.SqlInt(_) => col.affinity == value.TextAffinity,
      value.SqlReal(_) => col.affinity == value.TextAffinity,
      value.SqlText(_) => {
        let numeric = col.affinity == value.NumericAffinity or col.affinity == value.IntegerAffinity or col.affinity == value.RealAffinity
        if numeric {
          match affinity.apply_for_storage(value.NumericAffinity, item) {
            value.SqlInt(_) => true,
            value.SqlReal(_) => true,
            else => false
          }
        } else {
          false
        }
      },
      else => false
    }
    if text_violation {
      match col.affinity {
        value.TextAffinity => { current_state = with_problem(current_state, f"NUMERIC value in {resolved.name}.{col.definition.name}") },
        else => { current_state = with_problem(current_state, f"TEXT value in {resolved.name}.{col.definition.name}") }
      }
    }
  }
  for rule in resolved.body.checks {
    let result = eval_expr(rule.expr, resolved, values)?
    match arithmetic.truth_of(result) {
      value.IsFalse => { current_state = with_problem(current_state, f"CHECK constraint failed in {resolved.name}") },
      else => {}
    }
  }
  for col in resolved.columns {
    for rule in col.definition.checks {
      let result = eval_expr(rule.expr, resolved, values)?
      match arithmetic.truth_of(result) {
        value.IsFalse => { current_state = with_problem(current_state, f"CHECK constraint failed in {resolved.name}") },
        else => {}
      }
    }
  }
  Ok(current_state)
}

proc expected_index_values(resolved: schema.Table, target: schema.Index, row: schema.Row) -> Result[List[value.Value], Error] {
  var expected: List[value.Value] = []
  for key in target.keys {
    if key.column == null {
      return Err(failure.DbError.Unsupported(feature: "expression index", message: f"index {target.name} uses an expression key"))
    }
    let position = key.column ?? 0
    expected += [row.values[position]]
  }
  if resolved.body.without_rowid {
    for index in resolved.indexes {
      if index.automatic and index.root_page == resolved.root_page {
        for pk_key in index.keys {
          if pk_key.column == null {
            return Err(failure.DbError.Unsupported(feature: "expression index", message: f"primary key of {resolved.name} uses an expression key"))
          }
          var covered = false
          for existing in target.keys {
            if existing.column == pk_key.column and existing.collation == pk_key.collation {
              covered = true
            }
          }
          if !covered {
            expected += [row.values[pk_key.column ?? 0]]
          }
        }
      }
    }
  } else {
    expected += [value.SqlInt(row.rowid ?? 0)]
  }
  Ok(expected)
}

proc check_index_content(state: Map[Str], snapshot: page.Snapshot, resolved: schema.Table, target: schema.Index, rows: List[schema.Row], key_parts: List[ordering.KeyPart], max_payload: Int) -> Result[Map[Str], Error] {
  var current_state = state
  var actual: Map[Int] = {}
  var actual_count = 0
  var previous: List[value.Value]? = null
  for entry in index.scan(snapshot, target.root_page, key_parts, tree.Forward, max_payload) {
    let encoded = encode_key(entry.values)?
    actual[encoded] = (actual.get(encoded) ?? 0) + 1
    actual_count += 1
    if target.unique {
      if previous != null {
        let prior = previous ?? []
        let prefix = target.keys.len()
        let has_null = has_prefix_null(entry.values, prefix)
        match ordering.compare_index(prior, entry.values, key_parts, prefix) {
          Ok(order) => {
            if order == 0 and !has_null {
              current_state = with_problem(current_state, f"non-unique entry in index {target.name}")
            }
          }
          Err(_) => {}
        }
      }
      previous = entry.values
    }
  }
  var expected: Map[Int] = {}
  var expected_count = 0
  for row in rows {
    let expected_values = expected_index_values(resolved, target, row)?
    let encoded = encode_key(expected_values)?
    expected[encoded] = (expected.get(encoded) ?? 0) + 1
    expected_count += 1
  }
  var mismatch = expected_count != actual_count
  for {key: k, value: count} in expected {
    if (actual.get(k) ?? 0) != count {
      mismatch = true
    }
  }
  for {key: k, value: count} in actual {
    if (expected.get(k) ?? 0) != count {
      mismatch = true
    }
  }
  if mismatch {
    current_state = with_problem(current_state, f"wrong # of entries in index {target.name}")
  }
  Ok(current_state)
}

pure has_prefix_null(values: List[value.Value], prefix: Int) -> Bool {
  var found = false
  for i in range(prefix) {
    if i < values.len() and values[i] is value.SqlNull {
      found = true
    }
  }
  found
}

proc check_table_content(state: Map[Str], snapshot: page.Snapshot, resolved: schema.Table, quick: Bool, max_payload: Int) -> Result[Map[Str], Error] {
  var current_state = state
  let rows = scan_rows_raw(snapshot, resolved, max_payload)?
  for row in rows {
    current_state = check_row_constraints(current_state, resolved, row)?
  }
  if quick {
    return Ok(current_state)
  }
  for target in resolved.indexes {
    if target.automatic and target.root_page == resolved.root_page {
      continue
    }
    let key_parts = catalog.index_key_parts(resolved, target)?
    current_state = check_index_content(current_state, snapshot, resolved, target, rows, key_parts, max_payload)?
  }
  Ok(current_state)
}

proc problems_lines(state: Map[Str]) -> List[Str] {
  var lines: List[Str] = []
  for {key: key, value: _v} in state {
    if key.starts_with("p") {
      lines += [key[1..]]
    }
  }
  lines
}

pure is_schema_table_name(name: Str) -> Bool {
  let lower = ascii_lower(name)
  lower == "sqlite_schema" or lower == "sqlite_master"
}

proc raw_schema_view_named(snapshot: page.Snapshot, max_payload: Int, name: Str) -> Result[Bool, Error] {
  if snapshot.page_count == 0 {
    return Ok(false)
  }
  let scanned = raw_scan_table_page(snapshot, 1, RawScan(visited: {}, rows: []), 1, max_payload)?
  for entry in scanned.rows {
    if entry.all_null {
      return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row"))
    }
    let vals = match record.decode(entry.payload) {
      Ok(values) => values,
      Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: 1, message: message)) },
      Err(error) => { return Err(error) },
    }
    if vals.len() == 5 {
      let kind = match vals[0] {
        value.SqlText(data) => decode_raw_text(data),
        else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: type is not text")) },
      }
      if kind == "view" {
        let obj_name = match vals[1] {
          value.SqlText(data) => decode_raw_text(data),
          else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: name is not text")) },
        }
        if same_text(obj_name, name) {
          return Ok(true)
        }
      }
    }
  }
  Ok(false)
}

proc find_scoped_target(tables: List[schema.Table], snapshot: page.Snapshot, max_payload: Int, name: Str) -> Result[ScopedTarget, Error] {
  for candidate in tables {
    if same_text(candidate.name, name) {
      return Ok(ScopedTable(candidate))
    }
  }
  if raw_schema_view_named(snapshot, max_payload, name)? {
    return Ok(ScopedView)
  }
  Err(failure.DbError.Sql(message: "no such table: " + name))
}

proc walk_table_tree(state: Map[Str], snapshot: page.Snapshot, page_count: Int, max_payload: Int, quick: Bool, resolved: schema.Table) -> Result[Map[Str], Error] {
  var current = state
  if resolved.body.without_rowid {
    var primary_root = false
    for target in resolved.indexes {
      if target.automatic and target.root_page == resolved.root_page {
        primary_root = true
        let key_parts = catalog.index_key_parts(resolved, target)?
        current = walk_index(current, snapshot, page_count, max_payload, key_parts, resolved.root_page, index_root_bounds(), !quick, 1)?
      }
    }
    if !primary_root {
      return Err(failure.DbError.Corrupt(page: resolved.root_page, message: f"table {resolved.name} has no primary key index"))
    }
  } else {
    current = walk_table(current, snapshot, page_count, max_payload, resolved.root_page, table_root_bounds(), 1)?
  }
  for target in resolved.indexes {
    if target.automatic and target.root_page == resolved.root_page {
      continue
    }
    let key_parts = catalog.index_key_parts(resolved, target)?
    current = walk_index(current, snapshot, page_count, max_payload, key_parts, target.root_page, index_root_bounds(), !quick, 1)?
  }
  Ok(current)
}

proc capped_lines(state: Map[Str], max_errors: Int) -> List[Str] {
  let lines = problems_lines(state)
  if lines.len() == 0 {
    let ok: List[Str] = ["ok"]
    return ok
  }
  let count = if lines.len() < max_errors { lines.len() } else { max_errors }
  var out: List[Str] = []
  var index = 0
  while index < count {
    out += [lines[index]]
    index += 1
  }
  out
}

proc run_check(snapshot: page.Snapshot, limits: transaction.Limits, quick: Bool, target: Str?, max_errors_requested: Int) -> Result[List[Str], Error] {
  let max_errors = if max_errors_requested > 0 { max_errors_requested } else { 100 }
  if snapshot.page_count == 0 {
    if target != null {
      return Err(failure.DbError.Sql(message: "no such table: " + (target ?? "")))
    }
    let empty: List[Str] = ["ok"]
    return Ok(empty)
  }
  let page_count = snapshot.page_count
  let max_payload = limits.value_bytes
  let schema_max = limits.sql_bytes + limits.value_bytes + 4096
  let tables = load_raw_tables(snapshot, limits, schema_max)?
  var state: Map[Str] = {}
  let lock_page = pagecodec.lock_byte_page(snapshot.format.page_size)?
  if lock_page >= 1 and lock_page <= page_count {
    state = with_visit(state, lock_page)
  }
  let page1 = source.read_page(snapshot, 1)?
  let freelist_trunk = raw_u32(page1, 32)
  let freelist_pages = raw_u32(page1, 36)
  if target == null {
    state = walk_table(state, snapshot, page_count, max_payload, 1, table_root_bounds(), 1)?
    for resolved in tables {
      state = walk_table_tree(state, snapshot, page_count, max_payload, quick, resolved)?
    }
    state = check_freelist(state, snapshot, freelist_trunk, freelist_pages, page_count)?
    var unused = 0
    for number in range(1, page_count + 1) {
      let key = f"v{number}"
      match state.get(key) {
        Ok(_) => {}
        Err(_) => {
          unused += 1
          if unused <= 100 {
            state = with_problem(state, f"Page {number} is never used")
          }
        }
      }
    }
    for resolved in tables {
      state = check_table_content(state, snapshot, resolved, quick, max_payload)?
    }
    return Ok(capped_lines(state, max_errors))
  }
  let wanted = target ?? ""
  if is_schema_table_name(wanted) {
    state = walk_table(state, snapshot, page_count, max_payload, 1, table_root_bounds(), 1)?
    state = check_freelist(state, snapshot, freelist_trunk, freelist_pages, page_count)?
    return Ok(capped_lines(state, max_errors))
  }
  match find_scoped_target(tables, snapshot, schema_max, wanted)? {
    ScopedView => {
      let ok: List[Str] = ["ok"]
      return Ok(ok)
    },
    ScopedTable(resolved) => {
      state = walk_table_tree(state, snapshot, page_count, max_payload, quick, resolved)?
      state = check_table_content(state, snapshot, resolved, quick, max_payload)?
      return Ok(capped_lines(state, max_errors))
    },
  }
}

## Walks the whole database read-only, or only the named table's trees, and reports "ok" or up to max_errors problems; every page is read at most once.
export proc integrity_check(snapshot: page.Snapshot, limits: transaction.Limits, target: Str?, max_errors: Int) -> Result[List[Str], failure.DbError] {
  match run_check(snapshot, limits, false, target, max_errors) {
    Ok(lines) => Ok(lines),
    Err(error) => Err(to_db_error(error))
  }
}

## Runs the structural walk, NOT NULL, CHECK and type checks without the index content cross-check, optionally on only the named table's trees and limited to max_errors problem rows.
export proc quick_check(snapshot: page.Snapshot, limits: transaction.Limits, target: Str?, max_errors: Int) -> Result[List[Str], failure.DbError] {
  match run_check(snapshot, limits, true, target, max_errors) {
    Ok(lines) => Ok(lines),
    Err(error) => Err(to_db_error(error))
  }
}

pure collation_value(name: Str) -> Result[value.Collation, Error] {
  let lower = ascii_lower(name)
  if lower == "binary" {
    Ok(value.Binary)
  } else if lower == "nocase" {
    Ok(value.NoCase)
  } else if lower == "rtrim" {
    Ok(value.RTrim)
  } else {
    Err(failure.DbError.Unsupported(feature: "custom collation", message: f"collation {name} is not supported"))
  }
}

pure column_position_by_name(columns: List[schema.Column], name: Str) -> Int? {
  let key = ascii_lower(name)
  var found: Int? = null
  var i = 0
  while i < columns.len() and found == null {
    if ascii_lower(columns[i].definition.name) == key {
      found = i
    }
    i += 1
  }
  found
}

proc raw_columns(body: ast.TableBody) -> Result[List[schema.Column], Error] {
  var columns: List[schema.Column] = []
  for item in body.columns {
    var collation = value.Binary
    if item.collation != null {
      let collation_name = item.collation ?? ""
      collation = collation_value(collation_name)?
    }
    let declared = item.declared_type ?? ""
    let column_affinity = affinity.affinity_from_declared_type(bytes.from_text(declared))
    columns += [schema.Column(definition: item, affinity: column_affinity, collation: collation, hidden: false)]
  }
  Ok(columns)
}

proc raw_indexed_key(columns: List[schema.Column], key: ast.IndexedColumn) -> Result[schema.IndexKey, Error] {
  match key.expr {
    ast.Column(reference) => {
      let found = column_position_by_name(columns, reference.name)
      if found == null {
        return Err(failure.DbError.Corrupt(page: 1, message: f"schema key names unknown column {reference.name}"))
      }
      let position = found ?? 0
      var collation = columns[position].collation
      if key.collation != null {
        let collation_name = key.collation ?? ""
        collation = collation_value(collation_name)?
      }
      Ok(schema.IndexKey(column: position, expr: key.expr, collation: collation, descending: key.descending))
    },
    else => Err(failure.DbError.Unsupported(feature: "expression primary key", message: "expression primary key is not supported"))
  }
}

proc build_raw_table(name: Str, root_page: Int, body: ast.TableBody, sql_text: Str) -> Result[schema.Table, Error] {
  let columns = raw_columns(body)?
  let pk_keys = derive_pk_keys(columns, body)?
  var column_level = true
  for constraint in body.keys {
    if constraint.primary {
      column_level = false
    }
  }
  var rowid_alias: Int? = null
  if !body.without_rowid and pk_keys.len() == 1 {
    let only = pk_keys[0]
    let position = only.column ?? -1
    if position >= 0 {
      let declared = columns[position].definition.declared_type ?? ""
      let is_integer = ascii_lower(declared) == "integer"
      let desc_exception = column_level and only.descending
      if is_integer and !desc_exception {
        rowid_alias = position
      }
    }
  }
  Ok(schema.Table(name: name, root_page: root_page, columns: columns, body: body, rowid_alias: rowid_alias, indexes: [], sql: sql_text))
}

proc load_raw_tables(snapshot: page.Snapshot, limits: transaction.Limits, max_payload: Int) -> Result[List[schema.Table], Error] {
  load_schema_raw(snapshot, limits, max_payload)
}

proc lookup_column(resolved: schema.Table, name: Str) -> Result[Int, Error] {
  for i in range(resolved.columns.len()) {
    if same_text(resolved.columns[i].definition.name, name) {
      return Ok(i)
    }
  }
  Err(failure.DbError.Unsupported(feature: "foreign key", message: f"unknown column {name} in foreign key on {resolved.name}"))
}

proc lookup_raw_table(tables: List[schema.Table], name: Str) -> schema.Table? {
  var found: schema.Table? = null
  for candidate in tables {
    if same_text(candidate.name, name) {
      found = candidate
    }
  }
  found
}

proc check_foreign_key(state: Map[Str], snapshot: page.Snapshot, tables: List[schema.Table], child: schema.Table, fk: ast.ForeignKey, fk_index: Int, max_payload: Int) -> Result[Map[Str], Error] {
  var current_state = state
  let parent_lookup = lookup_raw_table(tables, fk.table)
  if parent_lookup == null {
    return Err(failure.DbError.Corrupt(page: 1, message: "foreign key references missing table"))
  }
  let parent = parent_lookup ?? child
  var child_positions: List[Int] = []
  for column_name in fk.columns {
    child_positions += [lookup_column(child, column_name)?]
  }
  if child_positions.len() == 0 {
    return Ok(current_state)
  }
  var parent_positions: List[Int] = []
  if fk.parent_columns.len() > 0 {
    for column_name in fk.parent_columns {
      parent_positions += [lookup_column(parent, column_name)?]
    }
  } else {
    parent_positions = pk_column_positions(parent)
  }
  if parent_positions.len() != child_positions.len() {
    return Err(failure.DbError.Unsupported(feature: "foreign key", message: f"foreign key on {child.name} references {parent.name} with mismatched column count"))
  }
  var parent_keys: Map[Str] = {}
  let parent_rows = scan_rows_raw(snapshot, parent, max_payload)?
  for parent_row in parent_rows {
    var key_values: List[value.Value] = []
    var has_null = false
    for position in parent_positions {
      let item = parent_row.values[position]
      if item is value.SqlNull {
        has_null = true
      }
      key_values += [item]
    }
    if !has_null {
      let encoded = encode_key(key_values)?
      parent_keys[encoded] = "1"
    }
  }
  let child_rows = scan_rows_raw(snapshot, child, max_payload)?
  for child_row in child_rows {
    var key_values: List[value.Value] = []
    var has_null = false
    for j in range(child_positions.len()) {
      let raw = child_row.values[child_positions[j]]
      if raw is value.SqlNull {
        has_null = true
      }
      let parent_col = parent.columns[parent_positions[j]]
      key_values += [affinity.apply_for_storage(parent_col.affinity, raw)]
    }
    if has_null {
      continue
    }
    let encoded = encode_key(key_values)?
    match parent_keys.get(encoded) {
      Ok(_) => {}
      Err(_) => {
        let rid = if child_row.rowid == null { "NULL" } else { f"{child_row.rowid ?? 0}" }
        current_state = with_problem(current_state, f"{child.name} {rid} {parent.name} {fk_index}")
      }
    }
  }
  Ok(current_state)
}

proc run_foreign_key_check(snapshot: page.Snapshot, limits: transaction.Limits) -> Result[List[Str], Error] {
  let max_payload = limits.value_bytes
  let schema_max = limits.sql_bytes + limits.value_bytes + 4096
  let tables = load_raw_tables(snapshot, limits, schema_max)?
  var state: Map[Str] = {}
  for child in tables {
    var index = 0
    for col in child.columns {
      let maybe = col.definition.references
      if maybe != null {
        let fk = maybe ?? ast.ForeignKey(columns: [], table: "", parent_columns: [], on_delete: ast.NoAction, on_update: ast.NoAction, deferred: false)
        var with_columns = fk
        if fk.columns.len() == 0 {
          with_columns = ast.ForeignKey(columns: [col.definition.name], table: fk.table, parent_columns: fk.parent_columns, on_delete: fk.on_delete, on_update: fk.on_update, deferred: fk.deferred)
        }
        state = check_foreign_key(state, snapshot, tables, child, with_columns, index, max_payload)?
        index += 1
      }
    }
    for fk in child.body.foreign_keys {
      state = check_foreign_key(state, snapshot, tables, child, fk, index, max_payload)?
      index += 1
    }
  }
  Ok(problems_lines(state))
}

## Reports foreign key violations as "table rowid parent fkid" lines; an empty list means no violations.
export proc foreign_key_check(snapshot: page.Snapshot, limits: transaction.Limits) -> Result[List[Str], failure.DbError] {
  match run_foreign_key_check(snapshot, limits) {
    Ok(lines) => Ok(lines),
    Err(error) => Err(to_db_error(error))
  }
}

proc raw_u16(data: Bytes, at: Int) -> Int {
  ((data.byte_at(at) ?? 0) * 256) + (data.byte_at(at + 1) ?? 0)
}

proc raw_u32(data: Bytes, at: Int) -> Int {
  ((data.byte_at(at) ?? 0) * 16777216) + ((data.byte_at(at + 1) ?? 0) * 65536) + ((data.byte_at(at + 2) ?? 0) * 256) + (data.byte_at(at + 3) ?? 0)
}

proc decode_raw_text(data: Bytes) -> Str {
  var out: List[Int] = []
  for i in range(data.len()) {
    let b = data.byte_at(i) ?? 0
    if b < 128 {
      out += [b]
    } else {
      out += [192 + (b / 64)]
      out += [128 + (b % 64)]
    }
  }
  match bytes.from_ints(out) {
    Ok(encoded) => encoded.decode_lossy(),
    Err(_) => data.decode_lossy()
  }
}

pure raw_table_local(usable_size: Int, payload_size: Int) -> Int {
  let max_local = usable_size - 35
  let min_local = ((usable_size - 12) * 32 / 255) - 23
  if payload_size <= max_local {
    return payload_size
  }
  let surplus = min_local + ((payload_size - min_local) % (usable_size - 4))
  if surplus <= max_local { surplus } else { min_local }
}

pure raw_index_local(usable_size: Int, payload_size: Int) -> Int {
  let max_local = ((usable_size - 12) * 64 / 255) - 23
  let min_local = ((usable_size - 12) * 32 / 255) - 23
  if payload_size <= max_local {
    return payload_size
  }
  let surplus = min_local + ((payload_size - min_local) % (usable_size - 4))
  if surplus <= max_local { surplus } else { min_local }
}

proc raw_assemble_payload(snapshot: page.Snapshot, page_number: Int, image: Bytes, usable_size: Int, payload_start: Int, n_payload: Int, local: Int, max_payload: Int) -> Result[Bytes, Error] {
  if n_payload > max_payload {
    return Err(failure.DbError.TooBig(message: f"payload size {n_payload} exceeds limit {max_payload}"))
  }
  if n_payload < 0 or local < 0 or local > n_payload {
    return Err(failure.DbError.Corrupt(page: page_number, message: "invalid cell payload length"))
  }
  if payload_start < 0 or payload_start + local > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "cell payload extends past the page"))
  }
  let first = image[payload_start..payload_start + local]
  if local == n_payload {
    return Ok(first)
  }
  if payload_start + local + 4 > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "overflow link extends past the page"))
  }
  var parts: List[Bytes] = [first]
  var collected = local
  var next = raw_u32(image, payload_start + local)
  var seen: Map[Str] = {}
  var steps = 0
  while collected < n_payload {
    steps += 1
    if steps > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: next, message: "overflow chain is too long"))
    }
    if next < 1 or next > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside 1..{snapshot.page_count}"))
    }
    let key = f"{next}"
    match seen.get(key) {
      Ok(_) => { return Err(failure.DbError.Corrupt(page: next, message: f"overflow chain revisits page {next}")) },
      Err(_) => {}
    }
    seen[key] = "1"
    let overflow_image = source.read_page(snapshot, next)?
    let capacity = usable_size - 4
    if capacity <= 0 {
      return Err(failure.DbError.Corrupt(page: next, message: "overflow page has no capacity"))
    }
    let remaining = n_payload - collected
    let take = if capacity < remaining { capacity } else { remaining }
    parts += [overflow_image[4..4 + take]]
    collected += take
    if collected < n_payload {
      let link = raw_u32(overflow_image, 0)
      if link == 0 {
        return Err(failure.DbError.Corrupt(page: next, message: "overflow chain ends before the declared payload size"))
      }
      next = link
    }
  }
  let full = bytes.concat(parts)
  if full.len() != n_payload {
    return Err(failure.DbError.Corrupt(page: page_number, message: "assembled payload length mismatch"))
  }
  Ok(full)
}

proc raw_page_payload(snapshot: page.Snapshot, page_number: Int, image: Bytes, usable_size: Int, payload_size: Int, payload_start: Int, is_index: Bool, max_payload: Int) -> Result[Bytes, Error] {
  let local = if is_index { raw_index_local(usable_size, payload_size) } else { raw_table_local(usable_size, payload_size) }
  raw_assemble_payload(snapshot, page_number, image, usable_size, payload_start, payload_size, local, max_payload)
}

proc raw_table_leaf_entry(snapshot: page.Snapshot, page_number: Int, image: Bytes, usable_size: Int, cell_at: Int, max_payload: Int) -> Result[RawEntry, Error] {
  let size_varint = varint.decode_at(image, cell_at)?
  let payload_size = size_varint.value.word_and(4294967295)
  let row_varint = varint.decode_at(image, size_varint.next)?
  if row_varint.next < usable_size and (image.byte_at(row_varint.next) ?? 0) == 0 {
    return Ok(RawEntry(key: row_varint.value, payload: bytes.from_text(""), all_null: true))
  }
  let payload = raw_page_payload(snapshot, page_number, image, usable_size, payload_size, row_varint.next, false, max_payload)?
  Ok(RawEntry(key: row_varint.value, payload: payload, all_null: false))
}

proc raw_index_entry(snapshot: page.Snapshot, page_number: Int, image: Bytes, usable_size: Int, cell_at: Int, interior: Bool, max_payload: Int) -> Result[RawEntry, Error] {
  let varint_at = if interior { cell_at + 4 } else { cell_at }
  if varint_at >= usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index cell starts outside the page"))
  }
  let size_varint = varint.decode_at(image, varint_at)?
  let payload_size = size_varint.value.word_and(4294967295)
  let payload = raw_page_payload(snapshot, page_number, image, usable_size, payload_size, size_varint.next, true, max_payload)?
  Ok(RawEntry(key: 0, payload: payload, all_null: false))
}

proc raw_scan_table_page(snapshot: page.Snapshot, page_number: Int, state: RawScan, depth: Int, max_payload: Int) -> Result[RawScan, Error] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: page_number, message: "table scan depth exceeds the limit"))
  }
  if page_number < 1 or page_number > snapshot.page_count {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is outside 1..{snapshot.page_count}"))
  }
  let key = f"r{page_number}"
  match state.visited.get(key) {
    Ok(_) => { return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is visited twice")) },
    Err(_) => {}
  }
  var visited = state.visited
  visited[key] = "1"
  var rows = state.rows
  let image = source.read_page(snapshot, page_number)?
  let usable_size = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  let hdr = if page_number == 1 { 100 } else { 0 }
  if hdr + 8 > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "b-tree header exceeds usable size"))
  }
  let kind = image.byte_at(hdr) ?? 0
  if kind == 5 {
    if hdr + 12 > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "interior table header exceeds usable size"))
    }
    let ncell = raw_u16(image, hdr + 3)
    let ptr_start = hdr + 12
    if ptr_start + ncell * 2 > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "cell pointer array exceeds usable size"))
    }
    for i in range(ncell) {
      let cell_at = (raw_u16(image, ptr_start + i * 2)).word_and(page_size - 1)
      if cell_at + 4 > usable_size {
        return Err(failure.DbError.Corrupt(page: page_number, message: "table interior cell exceeds usable size"))
      }
      let child = raw_u32(image, cell_at)
      let scanned = raw_scan_table_page(snapshot, child, RawScan(visited: visited, rows: rows), depth + 1, max_payload)?
      visited = scanned.visited
      rows = scanned.rows
    }
    let right = raw_u32(image, hdr + 8)
    let last = raw_scan_table_page(snapshot, right, RawScan(visited: visited, rows: rows), depth + 1, max_payload)?
    return Ok(RawScan(visited: last.visited, rows: last.rows))
  } else if kind == 13 {
    let ncell = raw_u16(image, hdr + 3)
    let ptr_start = hdr + 8
    if ptr_start + ncell * 2 > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "cell pointer array exceeds usable size"))
    }
    for i in range(ncell) {
      let cell_at = (raw_u16(image, ptr_start + i * 2)).word_and(page_size - 1)
      let entry = raw_table_leaf_entry(snapshot, page_number, image, usable_size, cell_at, max_payload)?
      rows += [entry]
    }
    return Ok(RawScan(visited: visited, rows: rows))
  }
  Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not a table b-tree page"))
}

proc raw_scan_index_page(snapshot: page.Snapshot, page_number: Int, state: RawScan, depth: Int, max_payload: Int) -> Result[RawScan, Error] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index scan depth exceeds the limit"))
  }
  if page_number < 1 or page_number > snapshot.page_count {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is outside 1..{snapshot.page_count}"))
  }
  let key = f"r{page_number}"
  match state.visited.get(key) {
    Ok(_) => { return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is visited twice")) },
    Err(_) => {}
  }
  var visited = state.visited
  visited[key] = "1"
  var rows = state.rows
  let image = source.read_page(snapshot, page_number)?
  let usable_size = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  let hdr = if page_number == 1 { 100 } else { 0 }
  if hdr + 8 > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "b-tree header exceeds usable size"))
  }
  let kind = image.byte_at(hdr) ?? 0
  if kind == 2 {
    if hdr + 12 > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "interior index header exceeds usable size"))
    }
    let ncell = raw_u16(image, hdr + 3)
    let ptr_start = hdr + 12
    if ptr_start + ncell * 2 > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "cell pointer array exceeds usable size"))
    }
    for i in range(ncell) {
      let cell_at = (raw_u16(image, ptr_start + i * 2)).word_and(page_size - 1)
      if cell_at + 4 > usable_size {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index interior cell exceeds usable size"))
      }
      let child = raw_u32(image, cell_at)
      let scanned = raw_scan_index_page(snapshot, child, RawScan(visited: visited, rows: rows), depth + 1, max_payload)?
      visited = scanned.visited
      rows = scanned.rows
      let entry = raw_index_entry(snapshot, page_number, image, usable_size, cell_at, true, max_payload)?
      rows += [entry]
    }
    let right = raw_u32(image, hdr + 8)
    let last = raw_scan_index_page(snapshot, right, RawScan(visited: visited, rows: rows), depth + 1, max_payload)?
    return Ok(RawScan(visited: last.visited, rows: last.rows))
  } else if kind == 10 {
    let ncell = raw_u16(image, hdr + 3)
    let ptr_start = hdr + 8
    if ptr_start + ncell * 2 > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "cell pointer array exceeds usable size"))
    }
    for i in range(ncell) {
      let cell_at = (raw_u16(image, ptr_start + i * 2)).word_and(page_size - 1)
      let entry = raw_index_entry(snapshot, page_number, image, usable_size, cell_at, false, max_payload)?
      rows += [entry]
    }
    return Ok(RawScan(visited: visited, rows: rows))
  }
  Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not an index b-tree page"))
}

proc convert_stored_raw(affinity_kind: value.Affinity, item: value.Value) -> value.Value {
  match affinity_kind {
    value.RealAffinity => match item {
      value.SqlInt(number) => value.SqlReal(number.float()),
      else => item
    },
    else => item
  }
}

proc column_default_raw(col: schema.Column) -> Result[value.Value, Error] {
  if col.definition.default_value == null {
    return Ok(affinity.apply_for_storage(col.affinity, value.SqlNull))
  }
  let expr = col.definition.default_value ?? ast.Literal(value.SqlNull)
  let raw = match expr {
    ast.Literal(item) => item,
    ast.Boolean(flag) => if flag { value.SqlInt(1) } else { value.SqlInt(0) },
    ast.Unary(ast.Negate, inner) => match inner {
      ast.Literal(value.SqlInt(number)) => value.SqlInt(-number),
      ast.Literal(value.SqlReal(number)) => value.SqlReal(-number),
      else => { return Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported")) }
    },
    else => { return Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported")) }
  }
  Ok(affinity.apply_for_storage(col.affinity, raw))
}

proc rowid_positions_raw(count: Int) -> List[Int] {
  var positions: List[Int] = []
  for i in range(count) {
    positions += [i]
  }
  positions
}

proc storage_positions_raw(resolved: schema.Table) -> Result[List[Int], Error] {
  var primary_keys: List[schema.IndexKey] = []
  for index in resolved.indexes {
    if index.automatic and index.root_page == resolved.root_page {
      primary_keys = index.keys
    }
  }
  if primary_keys.len() == 0 {
    return Err(failure.DbError.Corrupt(page: resolved.root_page, message: f"WITHOUT ROWID table {resolved.name} has no primary key index"))
  }
  var positions: List[Int] = []
  for _ in range(resolved.columns.len()) {
    positions += [-1]
  }
  var next = 0
  for key in primary_keys {
    let column = key.column ?? -1
    if column < 0 or column >= resolved.columns.len() {
      return Err(failure.DbError.Unsupported(feature: "expression primary key", message: "expression primary key is not supported"))
    }
    if positions[column] != -1 {
      return Err(failure.DbError.Corrupt(page: resolved.root_page, message: "duplicate primary key column"))
    }
    positions[column] = next
    next += 1
  }
  for i in range(resolved.columns.len()) {
    if positions[i] == -1 {
      positions[i] = next
      next += 1
    }
  }
  Ok(positions)
}

proc map_row_raw(resolved: schema.Table, raw: List[value.Value], rowid: Int?, positions: List[Int]) -> Result[schema.Row, Error] {
  var out: List[value.Value] = []
  for i in range(resolved.columns.len()) {
    let col = resolved.columns[i]
    let pos = positions[i]
    var cell = value.SqlNull
    var is_alias = false
    if resolved.rowid_alias != null {
      let alias = resolved.rowid_alias ?? -1
      if alias == i and rowid != null {
        cell = value.SqlInt(rowid ?? 0)
        is_alias = true
      }
    }
    if !is_alias {
      if pos >= 0 and pos < raw.len() {
        cell = convert_stored_raw(col.affinity, raw[pos])
      } else {
        cell = column_default_raw(col)?
      }
    }
    out += [cell]
  }
  Ok(schema.Row(rowid: rowid, values: out))
}

proc scan_rows_raw(snapshot: page.Snapshot, resolved: schema.Table, max_payload: Int) -> Result[List[schema.Row], Error] {
  var rows: List[schema.Row] = []
  if resolved.body.without_rowid {
    let positions = storage_positions_raw(resolved)?
    let scanned = raw_scan_index_page(snapshot, resolved.root_page, RawScan(visited: {}, rows: []), 1, max_payload)?
    for entry in scanned.rows {
      if entry.all_null {
        return Err(failure.DbError.Corrupt(page: resolved.root_page, message: "index record header is empty"))
      }
      let raw = match record.decode(entry.payload) {
        Ok(values) => values,
        Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: resolved.root_page, message: message)) },
        Err(error) => { return Err(error) }
      }
      rows += [map_row_raw(resolved, raw, null, positions)?]
    }
  } else {
    let positions = rowid_positions_raw(resolved.columns.len())
    let scanned = raw_scan_table_page(snapshot, resolved.root_page, RawScan(visited: {}, rows: []), 1, max_payload)?
    for entry in scanned.rows {
      var raw: List[value.Value] = []
      if !entry.all_null {
        raw = match record.decode(entry.payload) {
          Ok(values) => values,
          Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: resolved.root_page, message: message)) },
          Err(error) => { return Err(error) }
        }
      }
      rows += [map_row_raw(resolved, raw, entry.key, positions)?]
    }
  }
  Ok(rows)
}

proc derive_pk_keys(columns: List[schema.Column], body: ast.TableBody) -> Result[List[schema.IndexKey], Error] {
  var pk_keys: List[schema.IndexKey] = []
  var has_constraint_pk = false
  for constraint in body.keys {
    if constraint.primary {
      has_constraint_pk = true
      for key in constraint.columns {
        pk_keys += [raw_indexed_key(columns, key)?]
      }
    }
  }
  if !has_constraint_pk {
    for i in range(columns.len()) {
      let definition = columns[i].definition
      if definition.primary_key {
        let reference = ast.ColumnRef(schema: null, table: null, name: definition.name, double_quoted: false)
        pk_keys += [schema.IndexKey(column: i, expr: ast.Column(reference), collation: columns[i].collation, descending: definition.primary_key_descending)]
      }
    }
  }
  Ok(pk_keys)
}

type AutoCandidate = {keys: List[schema.IndexKey], pk: Bool}
type AutoSlot = {keys: List[schema.IndexKey], pk: Bool, counter: Int}

pure auto_key_same(left: List[schema.IndexKey], right: List[schema.IndexKey]) -> Bool {
  if left.len() != right.len() { return false }
  var same = true
  for i in range(left.len()) {
    if left[i].column != right[i].column { same = false }
    if left[i].collation != right[i].collation { same = false }
  }
  same
}

pure ipk_deferred(columns: List[schema.Column], body: ast.TableBody, pk_keys: List[schema.IndexKey]) -> Bool {
  if pk_keys.len() != 1 { return false }
  let only = pk_keys[0]
  let position = only.column ?? -1
  if position < 0 { return false }
  var column_level = true
  for constraint in body.keys {
    if constraint.primary { column_level = false }
  }
  let declared = columns[position].definition.declared_type ?? ""
  let is_integer = ascii_lower(declared) == "integer"
  let desc_exception = column_level and only.descending
  is_integer and !desc_exception
}

proc build_auto_defs(table_name: Str, root_page: Int, body: ast.TableBody, columns: List[schema.Column], pk_keys: List[schema.IndexKey], rowid_alias: Int?) -> Result[List[AutoDef], Error] {
  if body.without_rowid and pk_keys.len() == 0 {
    return Err(failure.DbError.Corrupt(page: root_page, message: f"WITHOUT ROWID table {table_name} has no primary key"))
  }
  let deferred = body.without_rowid and ipk_deferred(columns, body, pk_keys)
  var candidates: List[AutoCandidate] = []
  for i in range(columns.len()) {
    let definition = columns[i].definition
    var is_alias = false
    if rowid_alias != null {
      if (rowid_alias ?? -1) == i { is_alias = true }
    }
    if definition.primary_key and !is_alias and !deferred {
      let reference = ast.ColumnRef(schema: null, table: null, name: definition.name, double_quoted: false)
      let keys = [schema.IndexKey(column: i, expr: ast.Column(reference), collation: columns[i].collation, descending: definition.primary_key_descending)]
      candidates += [AutoCandidate(keys: keys, pk: true)]
    }
    if definition.unique {
      let reference = ast.ColumnRef(schema: null, table: null, name: definition.name, double_quoted: false)
      let keys = [schema.IndexKey(column: i, expr: ast.Column(reference), collation: columns[i].collation, descending: false)]
      candidates += [AutoCandidate(keys: keys, pk: false)]
    }
  }
  for constraint in body.keys {
    var keys: List[schema.IndexKey] = []
    for key in constraint.columns {
      keys += [raw_indexed_key(columns, key)?]
    }
    if keys.len() > 0 and !(constraint.primary and deferred) {
      candidates += [AutoCandidate(keys: keys, pk: constraint.primary)]
    }
  }
  if deferred {
    candidates += [AutoCandidate(keys: pk_keys, pk: true)]
  }
  var slots: List[AutoSlot] = []
  for candidate in candidates {
    var found = -1
    for s in range(slots.len()) {
      if found < 0 and auto_key_same(slots[s].keys, candidate.keys) {
        found = s
      }
    }
    if found >= 0 {
      if candidate.pk {
        var updated: List[AutoSlot] = []
        for s in range(slots.len()) {
          if s == found {
            updated += [AutoSlot(keys: slots[s].keys, pk: true, counter: slots[s].counter)]
          } else {
            updated += [slots[s]]
          }
        }
        slots = updated
      }
    } else {
      slots += [AutoSlot(keys: candidate.keys, pk: candidate.pk, counter: slots.len() + 1)]
    }
  }
  var autos: List[AutoDef] = []
  for slot in slots {
    let name = f"sqlite_autoindex_{table_name}_{slot.counter}"
    if body.without_rowid and slot.pk {
      autos += [AutoDef(name: name, keys: slot.keys, unique: true, root: root_page, need_row: false)]
    } else {
      autos += [AutoDef(name: name, keys: slot.keys, unique: true, root: 0, need_row: true)]
    }
  }
  Ok(autos)
}

proc validate_table_checks(table: schema.Table) -> Result[Unit, Error] {
  var empty_row: List[value.Value] = []
  for _ in range(table.columns.len()) {
    empty_row += [value.SqlNull]
  }
  for rule in table.body.checks {
    let _ = eval_expr(rule.expr, table, empty_row)?
  }
  for col in table.columns {
    for rule in col.definition.checks {
      let _ = eval_expr(rule.expr, table, empty_row)?
    }
  }
  Ok(())
}

proc claim_schema_root(roots: Map[Str], name: Str, root: Int, page_count: Int) -> Result[Map[Str], Error] {
  if root < 2 or root > page_count {
    return Err(failure.DbError.Corrupt(page: root, message: f"invalid root page {root} for {name}"))
  }
  let key = f"{root}"
  match roots.get(key) {
    Ok(other) => Err(failure.DbError.Corrupt(page: root, message: f"root page {root} is shared by {other} and {name}")),
    Err(_) => {
      var next = roots
      next[key] = name
      Ok(next)
    }
  }
}

proc require_pending_table(tables: List[PendingTable], name: Str) -> Result[PendingTable, Error] {
  for candidate in tables {
    if same_text(candidate.name, name) {
      return Ok(candidate)
    }
  }
  Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: index references missing table {name}"))
}

proc load_schema_raw(snapshot: page.Snapshot, limits: transaction.Limits, max_payload: Int) -> Result[List[schema.Table], Error] {
  if snapshot.page_count == 0 {
    return Ok([])
  }
  let scanned = raw_scan_table_page(snapshot, 1, RawScan(visited: {}, rows: []), 1, max_payload)?
  var pending_tables: List[PendingTable] = []
  var pending_explicit: List[PendingExplicit] = []
  var auto_rows: Map[AutoRow] = {}
  var matched_auto: Map[Str] = {}
  var roots: Map[Str] = {}
  for entry in scanned.rows {
    if entry.all_null {
      return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row"))
    }
    let vals = match record.decode(entry.payload) {
      Ok(values) => values,
      Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: 1, message: message)) },
      Err(error) => { return Err(error) }
    }
    if vals.len() != 5 {
      return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: expected 5 fields"))
    }
    let kind = match vals[0] {
      value.SqlText(data) => decode_raw_text(data),
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: type is not text")) }
    }
    let name = match vals[1] {
      value.SqlText(data) => decode_raw_text(data),
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: name is not text")) }
    }
    let tbl_name = match vals[2] {
      value.SqlText(data) => decode_raw_text(data),
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: tbl_name is not text")) }
    }
    let root = match vals[3] {
      value.SqlInt(number) => number,
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: rootpage is not an integer")) }
    }
    let sql_text_opt: Str? = match vals[4] {
      value.SqlText(data) => if data.len() == 0 { null } else { decode_raw_text(data) },
      value.SqlNull => null,
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: sql is not text")) }
    }
    if sql_text_opt != null {
      let sql_text = sql_text_opt ?? ""
      let b0 = sql_text.byte_at(0) ?? 0
      let b1 = sql_text.byte_at(1) ?? 0
      let is_cr = (b0 == 67 or b0 == 99) and (b1 == 82 or b1 == 114)
      if !is_cr {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row"))
      }
      let parsed = match parser.parse_next(sql_text, limits) {
        Ok(maybe) => maybe,
        Err(error) => { return Err(error) }
      }
      if parsed == null {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: empty sql"))
      }
      let rest = match parser.parse_next(parsed.tail, limits) {
        Ok(maybe) => maybe,
        Err(error) => { return Err(error) }
      }
      if rest != null {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: schema sql has more than one statement"))
      }
      match parsed.statement {
        ast.MakeTable(create) => {
          let body = match create.definition {
            ast.DefineColumns(columns) => columns,
            ast.DefineSelect(_) => { return Err(failure.DbError.Unsupported(feature: "create table as select", message: "CREATE TABLE AS SELECT schema format is not supported")) }
          }
          let table_name = create.name.name
          roots = claim_schema_root(roots, name, root, snapshot.page_count)?
          let base = build_raw_table(table_name, root, body, sql_text)?
          validate_table_checks(base)?
          let pk_keys = derive_pk_keys(base.columns, body)?
          let autos = build_auto_defs(table_name, root, body, base.columns, pk_keys, base.rowid_alias)?
          pending_tables += [PendingTable(name: table_name, root_page: root, columns: base.columns, body: body, rowid_alias: base.rowid_alias, sql: sql_text, autos: autos)]
        },
        ast.MakeIndex(create) => {
          let index_name = create.name.name
          roots = claim_schema_root(roots, name, root, snapshot.page_count)?
          if !same_text(index_name, name) {
            return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: index {name} name mismatch"))
          }
          if !same_text(create.table, tbl_name) {
            return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: index {name} table mismatch"))
          }
          let table = require_pending_table(pending_tables, create.table)?
          if create.filter != null {
            return Err(failure.DbError.Unsupported(feature: "partial index", message: "partial index is not supported"))
          }
          var keys: List[schema.IndexKey] = []
          for key in create.columns {
            keys += [raw_indexed_key(table.columns, key)?]
          }
          pending_explicit += [PendingExplicit(name: index_name, tbl_name: create.table, root_page: root, unique: create.unique, keys: keys, sql: sql_text)]
        },
        ast.MakeView(_) => {
          if root != 0 {
            return Err(failure.DbError.Corrupt(page: 1, message: f"view {name} has root page {root}"))
          }
        },
        ast.MakeTrigger(_) => {
          if root != 0 {
            return Err(failure.DbError.Corrupt(page: 1, message: f"trigger {name} has root page {root}"))
          }
        },
        else => { return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: unknown object type {kind}")) }
      }
    } else {
      if name.byte_len() == 0 {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: empty index name"))
      }
      roots = claim_schema_root(roots, name, root, snapshot.page_count)?
      let key = ascii_lower(name)
      auto_rows[key] = AutoRow(root: root, tbl_name: tbl_name)
    }
  }
  var tables: List[schema.Table] = []
  for pending in pending_tables {
    var indexes: List[schema.Index] = []
    for auto in pending.autos {
      var root = auto.root
      if auto.need_row {
        let key = ascii_lower(auto.name)
        match auto_rows.get(key) {
          Ok(row) => {
            if !same_text(row.tbl_name, pending.name) {
              return Err(failure.DbError.Corrupt(page: 1, message: f"automatic index {auto.name} belongs to {row.tbl_name}, not {pending.name}"))
            }
            root = row.root
            matched_auto[key] = "1"
          },
          Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"missing automatic index {auto.name} for table {pending.name}")) }
        }
      } else {
        matched_auto[ascii_lower(auto.name)] = "1"
      }
      indexes += [schema.Index(name: auto.name, table: pending.name, root_page: root, unique: auto.unique, automatic: true, keys: auto.keys, filter: null, sql: null)]
    }
    for explicit in pending_explicit {
      if same_text(explicit.tbl_name, pending.name) {
        indexes += [schema.Index(name: explicit.name, table: pending.name, root_page: explicit.root_page, unique: explicit.unique, automatic: false, keys: explicit.keys, filter: null, sql: explicit.sql)]
      }
    }
    tables += [schema.Table(name: pending.name, root_page: pending.root_page, columns: pending.columns, body: pending.body, rowid_alias: pending.rowid_alias, indexes: indexes, sql: pending.sql)]
  }
  for {key: key, value: row} in auto_rows {
    match matched_auto.get(key) {
      Ok(_) => {}
      Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: automatic index {row.tbl_name} has no matching constraint")) }
    }
  }
  Ok(tables)
}

proc lenient_open(path: Path) -> Result[page.Snapshot, failure.DbError] {
  let real = match path.resolve() {
    Ok(found) => found,
    Err(error) => { return Err(failure.DbError.CantOpen(message: error.message)) }
  }
  let meta = match fs.stat(real, follow_symlinks: true) {
    Ok(stat) => stat,
    Err(error) => { return Err(failure.DbError.CantOpen(message: error.message)) }
  }
  if meta.size < 100 {
    return Err(failure.DbError.NotADatabase(message: "file is not a database"))
  }
  let head = match bytes.read_at(real, offset: 0, length: 100, regular: true) {
    Ok(data) => data,
    Err(error) => { return Err(failure.DbError.Io(operation: "read header", message: error.message)) }
  }
  if head.len() < 100 or head[..16].hex() != "53514c69746520666f726d6174203300" {
    return Err(failure.DbError.NotADatabase(message: "file is not a database"))
  }
  let raw_size = raw_u16(head, 16)
  let page_size = if raw_size == 1 { 65536 } else { raw_size }
  let reserved = head.byte_at(20) ?? 0
  let usable_size = page_size - reserved
  let change_counter = raw_u32(head, 24)
  let header_pages = raw_u32(head, 28)
  let version_valid_for = raw_u32(head, 92)
  let file_pages = meta.size / page_size
  let trusted = header_pages > 0 and version_valid_for == change_counter
  let page_count = if trusted { header_pages } else { file_pages }
  if meta.size < page_count * page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"database of {meta.size} bytes is shorter than {page_count} pages"))
  }
  Ok(page.Snapshot(
    path: real,
    base: page.Generation(change_counter: change_counter, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: page_size, usable_size: usable_size),
    page_count: page_count,
    overlay: {},
    frames: {},
    wal_path: null,
  ))
}

## Opens a read-only snapshot, tolerating header schema format values that SQLite ignores on read.
export proc open_database(path: Path) -> Result[page.Snapshot, failure.DbError] {
  match source.open_quiescent(path) {
    Ok(snapshot) => Ok(snapshot),
    Err(error) => match error {
      failure.DbError.Unsupported {feature, message} => if feature == "schema format" { lenient_open(path) } else { Err(failure.DbError.Unsupported(feature: feature, message: message)) },
      else => Err(error)
    }
  }
}
