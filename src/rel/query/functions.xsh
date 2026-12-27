##! Function classification and scalar dispatch for the query executor over the scalar, date and JSON modules. classify_call tells a call's SQLite kind and arity from its name and argument count; call evaluates scalar, date and JSON functions and refuses unimplemented JSON functions and window functions by name.

use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.functions.date
use src.rel.functions.json as fn_json
use src.rel.functions.scalar
use src.rel.operators.window as window_ops

const JSON_NAMES = [
  "json", "json_array", "json_array_length", "json_error_position", "json_extract",
  "json_group_array", "json_group_object", "json_insert", "json_object", "json_patch",
  "json_pretty", "json_quote", "json_remove", "json_replace", "json_set",
  "json_type", "json_valid", "jsonb", "jsonb_array", "jsonb_extract", "jsonb_group_array",
  "jsonb_group_object", "jsonb_insert", "jsonb_object", "jsonb_patch", "jsonb_remove",
  "jsonb_replace", "jsonb_set", "->", "->>",
]

const AGGREGATE_NAMES = [
  "count", "sum", "total", "avg", "group_concat", "string_agg",
]

const JSON_SCALAR_NAMES = [
  "json", "json_array", "json_array_length", "json_error_position", "json_extract",
  "json_insert", "json_object", "json_patch",
  "json_pretty", "json_quote", "json_remove", "json_replace", "json_set",
  "json_type", "json_valid", "jsonb", "jsonb_array", "jsonb_extract",
  "jsonb_group_array", "jsonb_group_object", "jsonb_insert", "jsonb_object", "jsonb_patch", "jsonb_remove",
  "jsonb_replace", "jsonb_set", "->", "->>",
]

## The window operator kind for a built-in window function name, or null when the name is not one.
export pure window_kind(name: Str) -> window_ops.WindowKind? {
  let lower = ascii_fold(name)
  if lower == "row_number" { let out: window_ops.WindowKind? = window_ops.RowNumber; return out }
  if lower == "rank" { let out: window_ops.WindowKind? = window_ops.Rank; return out }
  if lower == "dense_rank" { let out: window_ops.WindowKind? = window_ops.DenseRank; return out }
  if lower == "percent_rank" { let out: window_ops.WindowKind? = window_ops.PercentRank; return out }
  if lower == "cume_dist" { let out: window_ops.WindowKind? = window_ops.CumeDist; return out }
  if lower == "ntile" { let out: window_ops.WindowKind? = window_ops.Ntile; return out }
  if lower == "lag" { let out: window_ops.WindowKind? = window_ops.Lag; return out }
  if lower == "lead" { let out: window_ops.WindowKind? = window_ops.Lead; return out }
  if lower == "first_value" { let out: window_ops.WindowKind? = window_ops.FirstValue; return out }
  if lower == "last_value" { let out: window_ops.WindowKind? = window_ops.LastValue; return out }
  if lower == "nth_value" { let out: window_ops.WindowKind? = window_ops.NthValue; return out }
  null
}

## Whether a name is an aggregate supported by fn-aggregate.
export pure aggregate_kind_name(name: Str) -> Bool {
  let lower = ascii_fold(name)
  lower == "count" or lower == "sum" or lower == "total" or lower == "avg" or lower == "min" or lower == "max" or lower == "group_concat" or lower == "string_agg" or lower == "json_group_array" or lower == "json_group_object"
}

## The SQLite category of a function call and whether its argument count is valid.
export enum CallClass { CallScalar, CallAggregate, CallWindow, CallJson, CallUnknown, CallWrongArgs }

## Classifies a call by case-insensitive name and argument count. min and max are aggregates with one argument and scalar comparisons with two or more; JSONB group aggregates and remaining JSON functions are JSON; an unknown name is distinguished from a known name with the wrong argument count.
export pure classify_call(name: Str, argc: Int) -> CallClass {
  let lower = ascii_fold(name)
  if name_in(JSON_SCALAR_NAMES, lower) { return CallJson }
  if window_kind(lower) != null { return CallWindow }
  if lower == "count" {
    if argc == 0 or argc == 1 { return CallAggregate }
    return CallWrongArgs
  }
  if lower == "sum" or lower == "total" or lower == "avg" or lower == "json_group_array" {
    if argc == 1 { return CallAggregate }
    return CallWrongArgs
  }
  if lower == "min" or lower == "max" {
    if argc == 0 { return CallWrongArgs }
    if argc == 1 { return CallAggregate }
    return CallScalar
  }
  if lower == "group_concat" {
    if argc == 1 or argc == 2 { return CallAggregate }
    return CallWrongArgs
  }
  if lower == "string_agg" or lower == "json_group_object" {
    if argc == 2 { return CallAggregate }
    return CallWrongArgs
  }
  if is_scalar_name(lower) {
    match check_scalar_arity(name, lower, argc) {
      Ok(_) => return CallScalar,
      Err(_) => return CallWrongArgs,
    }
  }
  if is_date_name(lower) {
    if lower == "timediff" and argc != 2 { return CallWrongArgs }
    return CallScalar
  }
  CallUnknown
}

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

pure name_in(names: List[Str], name: Str) -> Bool {
  for item in names {
    if item == name { return true }
  }
  false
}

pure wrong_arguments(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"wrong number of arguments to function {name}()")
}

pure unsupported_aggregate(name: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: "aggregate function", message: f"aggregate function {name} is not supported")
}

pure unsupported_window(name: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: "window function", message: f"window function {name} is not supported")
}

pure unsupported_json(name: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: "json function", message: f"JSON function {name} is not supported")
}

pure check_scalar_arity(name: Str, lower: Str, argc: Int) -> Result[Unit, failure.DbError] {
  var ok = false
  if lower == "abs" or lower == "hex" or lower == "length" or lower == "lower" or lower == "upper" or lower == "octet_length" or lower == "quote" or lower == "randomblob" or lower == "typeof" or lower == "zeroblob" {
    ok = argc == 1
  } else if lower == "char" {
    ok = true
  } else if lower == "coalesce" {
    ok = argc >= 2
  } else if lower == "ifnull" {
    ok = argc == 2
  } else if lower == "iif" or lower == "if" {
    ok = argc >= 2
  } else if lower == "instr" or lower == "nullif" {
    ok = argc == 2
  } else if lower == "min" or lower == "max" {
    ok = argc >= 2
  } else if lower == "ltrim" or lower == "rtrim" or lower == "trim" or lower == "round" {
    ok = argc == 1 or argc == 2
  } else if lower == "replace" {
    ok = argc == 3
  } else if lower == "substr" or lower == "substring" {
    ok = argc == 2 or argc == 3
  } else if lower == "sqlite_version" or lower == "changes" or lower == "total_changes" or lower == "last_insert_rowid" {
    ok = argc == 0
  } else if lower == "like" {
    ok = argc == 2 or argc == 3
  } else if lower == "glob" {
    ok = argc == 2
  } else if lower == "printf" {
    ok = true
  } else if lower == "format" {
    ok = argc >= 1
  }
  if ok { Ok(()) } else { Err(wrong_arguments(name)) }
}

pure is_scalar_name(name: Str) -> Bool {
  let names = [
    "abs", "char", "coalesce", "ifnull", "hex", "instr", "length", "lower", "upper",
    "ltrim", "rtrim", "trim", "max", "min", "nullif", "octet_length", "quote",
    "randomblob", "replace", "round", "substr", "substring", "typeof", "zeroblob", "iif", "if",
    "sqlite_version", "changes", "total_changes", "last_insert_rowid", "like", "glob",
    "printf", "format",
  ]
  name_in(names, name)
}

pure is_date_name(name: Str) -> Bool {
  let names = ["date", "time", "datetime", "julianday", "unixepoch", "strftime", "timediff"]
  name_in(names, name)
}

## Checks a JSON call's name and argument count, mapping unimplemented JSON functions to the JSON function feature.
export pure check_json_call(name: Str, argc: Int) -> Result[Unit, failure.DbError] {
  match fn_json.check_arguments(ascii_fold(name), argc) {
    Ok(_) => Ok(()),
    Err(failure.DbError.Unsupported {..}) => Err(unsupported_json(name)),
    Err(error) => Err(error),
  }
}

## Checks a function call before evaluation: unknown names and wrong arities fail with Sqlite's errors; aggregate and window calls fail Unsupported naming the feature, and JSON calls check their arity.
export pure check_call(name: Str, argc: Int, has_star: Bool, has_distinct: Bool, has_order: Bool, has_filter: Bool, has_over: Bool) -> Result[Unit, failure.DbError] {
  if argc > 1000 { return Err(failure.DbError.Sql(message: "too many arguments on function " + name)) }
  let lower = ascii_fold(name)
  if name_in(JSON_NAMES, lower) {
    check_json_call(name, argc)?
    if has_over { return Err(failure.DbError.Sql(message: f"{name}() may not be used as a window function")) }
    if has_filter { return Err(failure.DbError.Sql(message: f"FILTER may not be used with non-aggregate {name}()")) }
    return Ok(())
  }
  if has_over { return Err(unsupported_window(name)) }
  if window_kind(lower) != null { return Err(unsupported_window(name)) }
  if has_star or has_distinct or has_order or has_filter { return Err(unsupported_aggregate(name)) }
  if name_in(AGGREGATE_NAMES, lower) { return Err(unsupported_aggregate(name)) }
  if lower == "min" or lower == "max" {
    if argc == 0 { return Err(wrong_arguments(name)) }
    if argc == 1 { return Err(unsupported_aggregate(name)) }
  }
  if is_scalar_name(lower) {
    return check_scalar_arity(name, lower, argc)
  }
  if is_date_name(lower) {
    if lower == "timediff" and argc != 2 { return Err(wrong_arguments(name)) }
    return Ok(())
  }
  Err(failure.DbError.Sql(message: "no such function: " + name))
}

pure plain_operand(item: value.Value) -> relation.Operand {
  relation.Operand(value: item, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
}

proc call_json(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  match fn_json.operand_call(name, args, facts) {
    Ok(null) => Ok(null),
    Ok(found) => {
      let result = found ?? fn_json.JsonCallResult(value: value.SqlNull, json: false)
      let operand: relation.Operand? = relation.Operand(value: result.value, affinity: value.NoAffinity, collation: null, explicit: false, json: result.json)
      Ok(operand)
    },
    Err(failure.DbError.Unsupported {..}) => Err(unsupported_json(name)),
    Err(error) => Err(error),
  }
}

## Calls a scalar, date or JSON function by lowercase name; aggregate and window functions fail Unsupported and unknown names return null.
export proc call(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  let lower = ascii_fold(name)
  if name_in(JSON_NAMES, lower) { return call_json(lower, args, facts) }
  if window_kind(lower) != null { return Err(unsupported_window(name)) }
  match scalar.call(lower, args, facts)? {
    null => {},
    found => {
      let operand: relation.Operand? = plain_operand(found ?? value.SqlNull)
      return Ok(operand)
    },
  }
  match date.call(lower, args, facts)? {
    null => {},
    found => {
      let operand: relation.Operand? = plain_operand(found ?? value.SqlNull)
      return Ok(operand)
    },
  }
  let absent: relation.Operand? = null
  Ok(absent)
}
