##! SQLite 3.54.1 arithmetic, bit operations, concatenation and three-valued logical operators.

use src.contracts.value
use src.rel.value.number

type IntOutcome = {ok: Bool, value: Int}

pure normalize_null(v: value.Value) -> value.Value {
  match v {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { v }
    else => v
  }
}

pure int_value(v: value.Value) -> Int {
  match v {
    value.SqlInt(integer) => integer
    value.SqlReal(real_value) => number.real_to_integer(real_value)
    value.SqlText(data) => number.parse_integer_text(data).value
    value.SqlBlob(data) => number.parse_integer_text(data).value
    value.SqlNull => 0
  }
}

pure real_value(v: value.Value) -> Float {
  match v {
    value.SqlInt(integer) => integer.float()
    value.SqlReal(real_value) => real_value
    value.SqlText(data) => number.parse_real_text(data).value
    value.SqlBlob(data) => number.parse_real_text(data).value
    value.SqlNull => 0.0
  }
}

pure numeric_type(v: value.Value) -> value.Value {
  match v {
    value.SqlInt(_) => v
    value.SqlReal(_) => v
    value.SqlText(data) => numeric_bytes(data)
    value.SqlBlob(data) => numeric_bytes(data)
    value.SqlNull => v
  }
}

pure numeric_bytes(data: Bytes) -> value.Value {
  let scan = number.parse_real_text(data)
  let integer_scan = number.parse_integer_text(data)
  if scan.code <= 0 {
    if scan.code.word_and(2) == 0 and integer_scan.code <= 1 {
      return value.SqlInt(integer_scan.value)
    }
    return value.SqlReal(scan.value)
  }
  if scan.code.word_and(2) == 0 and integer_scan.code == 0 {
    return value.SqlInt(integer_scan.value)
  }
  value.SqlReal(scan.value)
}

pure checked_add(left: Int, right: Int) -> IntOutcome {
  if right > 0 and left > 9223372036854775807 - right { return IntOutcome(ok: false, value: 0) }
  if right < 0 and left < -9223372036854775807 - 1 - right { return IntOutcome(ok: false, value: 0) }
  IntOutcome(ok: true, value: left + right)
}

pure checked_subtract(left: Int, right: Int) -> IntOutcome {
  if right < 0 and left > 9223372036854775807 + right { return IntOutcome(ok: false, value: 0) }
  if right > 0 and left < -9223372036854775807 - 1 + right { return IntOutcome(ok: false, value: 0) }
  IntOutcome(ok: true, value: left - right)
}

pure checked_multiply(left: Int, right: Int) -> IntOutcome {
  if left == 0 or right == 0 { return IntOutcome(ok: true, value: 0) }
  let minimum = -9223372036854775807 - 1
  if left == -1 and right == minimum { return IntOutcome(ok: false, value: 0) }
  if right == -1 and left == minimum { return IntOutcome(ok: false, value: 0) }
  if left > 0 {
    if right > 0 {
      if left > 9223372036854775807 / right { return IntOutcome(ok: false, value: 0) }
    } else {
      if right < minimum / left { return IntOutcome(ok: false, value: 0) }
    }
  } else {
    if right > 0 {
      if left < minimum / right { return IntOutcome(ok: false, value: 0) }
    } else {
      if left < 9223372036854775807 / right { return IntOutcome(ok: false, value: 0) }
    }
  }
  IntOutcome(ok: true, value: left * right)
}

pure null_result(input: value.Value) -> Bool {
  match input {
    value.SqlNull => true
    value.SqlReal(real_value) => number.real_is_nan(real_value)
    else => false
  }
}

pure real_result(result: Float) -> value.Value {
  if number.real_is_nan(result) { return value.SqlNull }
  value.SqlReal(result)
}

pure add_fp(left: value.Value, right: value.Value) -> value.Value {
  real_result(real_value(left) + real_value(right))
}

pure subtract_fp(left: value.Value, right: value.Value) -> value.Value {
  real_result(real_value(left) - real_value(right))
}

pure multiply_fp(left: value.Value, right: value.Value) -> value.Value {
  real_result(real_value(left) * real_value(right))
}

## Adds two values with SQLite's overflow promotion from integer to real and NULL for NULL or NaN.
export pure add(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  let l = numeric_type(left)
  let r = numeric_type(right)
  match l {
    value.SqlInt(li) => match r {
      value.SqlInt(ri) => {
        let outcome = checked_add(li, ri)
        if outcome.ok { return value.SqlInt(outcome.value) }
        add_fp(left, right)
      }
      else => add_fp(left, right)
    }
    else => add_fp(left, right)
  }
}

## Subtracts right from left with SQLite's overflow promotion and NULL overload.
export pure subtract(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  let l = numeric_type(left)
  let r = numeric_type(right)
  match l {
    value.SqlInt(li) => match r {
      value.SqlInt(ri) => {
        let outcome = checked_subtract(li, ri)
        if outcome.ok { return value.SqlInt(outcome.value) }
        subtract_fp(left, right)
      }
      else => subtract_fp(left, right)
    }
    else => subtract_fp(left, right)
  }
}

## Multiplies two values with SQLite's overflow promotion and NULL overload.
export pure multiply(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  let l = numeric_type(left)
  let r = numeric_type(right)
  match l {
    value.SqlInt(li) => match r {
      value.SqlInt(ri) => {
        let outcome = checked_multiply(li, ri)
        if outcome.ok { return value.SqlInt(outcome.value) }
        multiply_fp(left, right)
      }
      else => multiply_fp(left, right)
    }
    else => multiply_fp(left, right)
  }
}

## Divides left by right. Division by zero or NULL gives NULL; integer overflow promotes to real.
export pure divide(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  let l = numeric_type(left)
  let r = numeric_type(right)
  match l {
    value.SqlInt(li) => match r {
      value.SqlInt(ri) => {
        if ri == 0 { return value.SqlNull }
        if ri == -1 and li == -9223372036854775807 - 1 {
          return real_result((li.float()) / (ri.float()))
        }
        return value.SqlInt(li / ri)
      }
      else => {
        let divisor = real_value(right)
        if divisor == 0.0 { return value.SqlNull }
        real_result(real_value(left) / divisor)
      }
    }
    else => {
      let divisor = real_value(right)
      if divisor == 0.0 { return value.SqlNull }
      real_result(real_value(left) / divisor)
    }
  }
}

## Computes left % right with SQLite's integer truncation and NULL for a zero divisor or NULL.
export pure remainder(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  let l = numeric_type(left)
  let r = numeric_type(right)
  match l {
    value.SqlInt(li) => match r {
      value.SqlInt(ri) => {
        if ri == 0 { return value.SqlNull }
        if ri == -1 { return value.SqlInt(0) }
        value.SqlInt(li % ri)
      }
      else => {
        var divisor = int_value(right)
        if divisor == 0 { return value.SqlNull }
        if divisor == -1 { divisor = 1 }
        real_result((int_value(left) % divisor).float())
      }
    }
    else => {
      var divisor = int_value(right)
      if divisor == 0 { return value.SqlNull }
      if divisor == -1 { divisor = 1 }
      real_result((int_value(left) % divisor).float())
    }
  }
}

## Unary minus: SQLite computes 0 - value, promoting int64 minimum to real.
export pure negate(input: value.Value) -> value.Value {
  subtract(value.SqlInt(0), input)
}

## Unary plus: SQLite leaves the value unchanged.
export pure plus(input: value.Value) -> value.Value {
  normalize_null(input)
}

## Bitwise AND over SQLite integer conversions, NULL on NULL.
export pure bit_and(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  value.SqlInt(int_value(left).word_and(int_value(right)))
}

## Bitwise OR over SQLite integer conversions, NULL on NULL.
export pure bit_or(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  value.SqlInt(int_value(left).word_or(int_value(right)))
}

## Bitwise NOT over SQLite integer conversion, NULL on NULL.
export pure bit_not(input: value.Value) -> value.Value {
  if null_result(input) { return value.SqlNull }
  value.SqlInt(int_value(input).word_xor(-1))
}

pure shift_word(value: Int, count: Int, leftward: Bool) -> Int {
  if count == 0 { return value }
  var direction_left = leftward
  var amount = count
  if amount < 0 {
    direction_left = !direction_left
    if amount > -64 { amount = 0 - amount } else { amount = 64 }
  }
  if amount >= 64 {
    if value >= 0 or direction_left { return 0 }
    return -1
  }
  if direction_left { return value.word_shl(amount) }
  var result = value.word_shr(amount)
  if value < 0 { result = result.word_or((-1).word_shl(64 - amount)) }
  result
}

## Left shift with SQLite's negative and large count rules.
export pure shift_left(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  value.SqlInt(shift_word(int_value(left), int_value(right), true))
}

## Right shift with SQLite's sign extension, negative and large count rules.
export pure shift_right(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  value.SqlInt(shift_word(int_value(left), int_value(right), false))
}

pure concat_bytes(v: value.Value) -> Bytes {
  match v {
    value.SqlInt(integer) => number.integer_text(integer)
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data
      else => b""
    }
    value.SqlText(data) => data
    value.SqlBlob(data) => data
    value.SqlNull => b""
  }
}

## Concatenates two non-NULL values as text, stringifying numbers with SQLite's canonical text.
export pure concat(left: value.Value, right: value.Value) -> value.Value {
  if null_result(left) or null_result(right) { return value.SqlNull }
  value.SqlText(bytes.concat([concat_bytes(left), concat_bytes(right)]))
}

## Three-valued truth of a value: NULL is unknown, numeric zero and non-numeric text are false, everything else true.
export pure truth_of(input: value.Value) -> value.Truth {
  let v = normalize_null(input)
  match v {
    value.SqlNull => value.IsUnknown
    value.SqlInt(integer) => if integer != 0 { value.IsTrue } else { value.IsFalse }
    value.SqlReal(real_value) => if real_value != 0.0 { value.IsTrue } else { value.IsFalse }
    value.SqlText(data) => if number.parse_real_text(data).value != 0.0 { value.IsTrue } else { value.IsFalse }
    value.SqlBlob(data) => if number.parse_real_text(data).value != 0.0 { value.IsTrue } else { value.IsFalse }
  }
}

## SQL NOT over a three-valued truth.
export pure not_truth(truth: value.Truth) -> value.Truth {
  match truth {
    value.IsTrue => value.IsFalse
    value.IsFalse => value.IsTrue
    value.IsUnknown => value.IsUnknown
  }
}

## SQL AND over three-valued truths: false dominates, true needs both true, otherwise unknown.
export pure and_truth(left: value.Truth, right: value.Truth) -> value.Truth {
  if left == value.IsFalse or right == value.IsFalse { return value.IsFalse }
  if left == value.IsTrue and right == value.IsTrue { return value.IsTrue }
  value.IsUnknown
}

## SQL OR over three-valued truths: true dominates, false needs both false, otherwise unknown.
export pure or_truth(left: value.Truth, right: value.Truth) -> value.Truth {
  if left == value.IsTrue or right == value.IsTrue { return value.IsTrue }
  if left == value.IsFalse and right == value.IsFalse { return value.IsFalse }
  value.IsUnknown
}
