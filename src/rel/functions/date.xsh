##! SQLite date and time functions over raw values.

use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.value.number

type DateTime = {
  i_jd: Int,
  year: Int,
  month: Int,
  day: Int,
  hour: Int,
  minute: Int,
  tz: Int,
  second: Float,
  valid_jd: Bool,
  valid_ymd: Bool,
  valid_hms: Bool,
  n_floor: Int,
  raw_s: Bool,
  is_error: Bool,
  use_subsec: Bool,
}

enum OutputKind { OutputDate, OutputTime, OutputDateTime, OutputJulianDay, OutputUnixEpoch }
enum FunctionKind { FunctionUnknown, FunctionStrftime, FunctionTimediff, FunctionSimple(OutputKind) }

type ParseOutcome = {ok: Bool, state: DateTime}
type TzOutcome = {ok: Bool, tz: Int}
type ModifierOutcome = {ok: Bool, state: DateTime}

const MAX_JULIAN_MS = 464269060799999
const EPOCH_JULIAN_MS = 210866760000000
const SECONDS_LIMIT = 464269992787968.0
const MINUTES_LIMIT = 7737900007424.0
const HOURS_LIMIT = 128969998336.0
const DAYS_LIMIT = 5373485.0
const MONTHS_LIMIT = 176546.0
const YEARS_LIMIT = 14713.0

pure empty_date() -> DateTime {
  DateTime(i_jd: 0, year: 0, month: 0, day: 0, hour: 0, minute: 0, tz: 0, second: 0.0,
    valid_jd: false, valid_ymd: false, valid_hms: false, n_floor: 0, raw_s: false,
    is_error: false, use_subsec: false)
}

pure datetime_error() -> DateTime {
  DateTime(i_jd: 0, year: 0, month: 0, day: 0, hour: 0, minute: 0, tz: 0, second: 0.0,
    valid_jd: false, valid_ymd: false, valid_hms: false, n_floor: 0, raw_s: false,
    is_error: true, use_subsec: false)
}

pure parse_ok(state: DateTime) -> ParseOutcome {
  ParseOutcome(ok: true, state: state)
}

pure parse_fail(input: DateTime) -> ParseOutcome {
  ParseOutcome(ok: false, state: input)
}

pure ok_outcome(state: DateTime) -> ModifierOutcome {
  ModifierOutcome(ok: true, state: state)
}

pure fail_outcome(input: DateTime) -> ModifierOutcome {
  ModifierOutcome(ok: false, state: input)
}

pure byte_at_or_zero(data: Bytes, index: Int) -> Int {
  if index < 0 { return 0 }
  data.byte_at(index) ?? 0
}

pure c_string(data: Bytes) -> Bytes {
  var i = 0
  let n = data.len()
  while i < n and (data.byte_at(i) ?? 0) != 0 { i += 1 }
  if i == n { return data }
  data[..i]
}

pure ascii_lower(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { return byte + 32 }
  byte
}

pure is_digit(byte: Int) -> Bool {
  byte >= 48 and byte <= 57
}

pure equals_ci(data: Bytes, literal: Str) -> Bool {
  let lit = bytes.from_text(literal)
  let n = lit.len()
  if data.len() != n { return false }
  var i = 0
  while i < n {
    if ascii_lower(data.byte_at(i) ?? 0) != ascii_lower(lit.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure prefix_ci(data: Bytes, start: Int, literal: Str) -> Bool {
  let lit = bytes.from_text(literal)
  let n = lit.len()
  if start < 0 or start + n > data.len() { return false }
  var i = 0
  while i < n {
    if ascii_lower(data.byte_at(start + i) ?? 0) != ascii_lower(lit.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure suffix_equals_ci(data: Bytes, start: Int, literal: Str) -> Bool {
  let lit = bytes.from_text(literal)
  let n = lit.len()
  if start < 0 or start > data.len() or data.len() - start != n { return false }
  var i = 0
  while i < n {
    if ascii_lower(data.byte_at(start + i) ?? 0) != ascii_lower(lit.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure contains_byte(data: Bytes, start: Int, target: Int) -> Bool {
  var i = start
  while i < data.len() {
    if (data.byte_at(i) ?? 0) == target { return true }
    i += 1
  }
  false
}

pure read_fixed_int(data: Bytes, start: Int, digits: Int, min_value: Int, max_value: Int) -> Int? {
  var value = 0
  var i = 0
  while i < digits {
    let byte = data.byte_at(start + i)
    if byte == null { return null }
    let code = byte ?? 0
    if code < 48 or code > 57 { return null }
    value = value * 10 + (code - 48)
    i += 1
  }
  if value < min_value or value > max_value { return null }
  value
}

pure days_in_month(year: Int, month: Int) -> Int {
  if month == 1 or month == 3 or month == 5 or month == 7 or month == 8 or month == 10 or month == 12 {
    return 31
  }
  if month != 2 { return 30 }
  if year % 4 == 0 and (year % 100 != 0 or year % 400 == 0) { return 29 }
  28
}

pure compute_floor(input: DateTime) -> DateTime {
  var p = input
  let max_day = days_in_month(p.year, p.month)
  if p.day > max_day {
    p.n_floor = p.day - max_day
  } else {
    p.n_floor = 0
  }
  p
}

pure valid_julian_day(i_jd: Int) -> Bool {
  i_jd >= 0 and i_jd <= MAX_JULIAN_MS
}

pure clear_ymd_hms_tz(input: DateTime) -> DateTime {
  var p = input
  p.valid_ymd = false
  p.valid_hms = false
  p.tz = 0
  p
}

pure compute_jd(input: DateTime) -> DateTime {
  if input.valid_jd { return input }
  var p = input
  var y = 0
  var m = 0
  var d = 0
  if p.valid_ymd {
    y = p.year
    m = p.month
    d = p.day
  } else {
    y = 2000
    m = 1
    d = 1
    if p.valid_hms and p.hour == 24 {
      p.hour = 0
      d = 2
    }
  }
  if y < -4713 or y > 9999 or p.raw_s {
    return datetime_error()
  }
  if m <= 2 {
    y -= 1
    m += 12
  }
  let a = (y + 4800) / 100
  let b = 38 - a + a / 4
  let x1 = 36525 * (y + 4716) / 100
  let x2 = 306001 * (m + 1) / 10000
  let sum = x1 + x2 + d + b
  let approx = (sum.float() - 1524.5) * 86400000.0
  p.i_jd = number.real_to_integer(approx)
  p.valid_jd = true
  if p.valid_hms {
    p.i_jd += p.hour * 3600000 + p.minute * 60000 + number.real_to_integer(p.second * 1000.0 + 0.5)
    if p.tz != 0 {
      p.i_jd -= p.tz * 60000
      p.valid_ymd = false
      p.valid_hms = false
      p.tz = 0
    }
  }
  p
}

pure compute_ymd(input: DateTime) -> DateTime {
  if input.valid_ymd { return input }
  var p = input
  if !p.valid_jd {
    p.year = 2000
    p.month = 1
    p.day = 1
  } else if !valid_julian_day(p.i_jd) {
    return datetime_error()
  } else {
    let z = (p.i_jd + 43200000) / 86400000
    let alpha = number.real_to_integer((z.float() + 32044.75) / 36524.25) - 52
    let a = z + 1 + alpha - ((alpha + 100) / 4) + 25
    let b = a + 1524
    let c = number.real_to_integer((b.float() - 122.1) / 365.25)
    let d = 36525 * c.word_and(32767) / 100
    let e = number.real_to_integer((b - d).float() / 30.6001)
    let x1 = number.real_to_integer(e.float() * 30.6001)
    p.day = b - d - x1
    p.month = if e < 14 { e - 1 } else { e - 13 }
    p.year = if p.month > 2 { c - 4716 } else { c - 4715 }
  }
  p.valid_ymd = true
  p
}

pure compute_hms(input: DateTime) -> DateTime {
  if input.valid_hms { return input }
  var p = compute_jd(input)
  let day_ms = (p.i_jd + 43200000) % 86400000
  p.second = (day_ms % 60000).float() / 1000.0
  let day_min = day_ms / 60000
  p.minute = day_min % 60
  p.hour = day_min / 60
  p.raw_s = false
  p.valid_hms = true
  p
}

pure compute_ymd_hms(input: DateTime) -> DateTime {
  compute_hms(compute_ymd(input))
}

pure set_raw_date_number(input: DateTime, raw_value: Float) -> DateTime {
  var p = input
  p.second = raw_value
  p.raw_s = true
  if raw_value >= 0.0 and raw_value < 5373484.5 {
    p.i_jd = number.real_to_integer(raw_value * 86400000.0 + 0.5)
    p.valid_jd = true
  }
  p
}

pure set_date_time_to_current(input: DateTime, now_ms: Int) -> ParseOutcome {
  var p = input
  let i_jd = now_ms + EPOCH_JULIAN_MS
  p.i_jd = i_jd
  if i_jd > 0 {
    p.valid_jd = true
    p.valid_ymd = false
    p.valid_hms = false
    p.tz = 0
    return parse_ok(p)
  }
  parse_fail(input)
}

pure auto_adjust_date(input: DateTime) -> DateTime {
  var p = input
  if !p.raw_s or p.valid_jd {
    p.raw_s = false
  } else if p.second >= -210866760000.0 and p.second <= 253402300799.0 {
    let raw_ms = p.second * 1000.0 + EPOCH_JULIAN_MS.float()
    p = clear_ymd_hms_tz(p)
    p.i_jd = number.real_to_integer(raw_ms + 0.5)
    p.valid_jd = true
    p.raw_s = false
  }
  p
}

pure parse_timezone(data: Bytes, start: Int) -> TzOutcome {
  var pos = start
  while number.is_space(byte_at_or_zero(data, pos)) { pos += 1 }
  let c = byte_at_or_zero(data, pos)
  if c == 45 or c == 43 {
    let sign = if c == 45 { -1 } else { 1 }
    pos += 1
    let hour_opt = read_fixed_int(data, pos, 2, 0, 14)
    if hour_opt == null { return TzOutcome(ok: false, tz: 0) }
    if byte_at_or_zero(data, pos + 2) != 58 { return TzOutcome(ok: false, tz: 0) }
    let minute_opt = read_fixed_int(data, pos + 3, 2, 0, 59)
    if minute_opt == null { return TzOutcome(ok: false, tz: 0) }
    let hour = hour_opt ?? 0
    let minute = minute_opt ?? 0
    pos += 5
    let tz = sign * (minute + hour * 60)
    while number.is_space(byte_at_or_zero(data, pos)) { pos += 1 }
    return TzOutcome(ok: byte_at_or_zero(data, pos) == 0, tz: tz)
  }
  if c == 90 or c == 122 {
    pos += 1
    while number.is_space(byte_at_or_zero(data, pos)) { pos += 1 }
    return TzOutcome(ok: byte_at_or_zero(data, pos) == 0, tz: 0)
  }
  TzOutcome(ok: c == 0, tz: 0)
}

pure parse_hh_mm_ss(data: Bytes, start: Int, input: DateTime) -> ParseOutcome {
  let hour_opt = read_fixed_int(data, start, 2, 0, 24)
  if hour_opt == null { return parse_fail(input) }
  if byte_at_or_zero(data, start + 2) != 58 { return parse_fail(input) }
  let minute_opt = read_fixed_int(data, start + 3, 2, 0, 59)
  if minute_opt == null { return parse_fail(input) }
  let hour = hour_opt ?? 0
  let minute = minute_opt ?? 0
  var pos = start + 5
  var second_value = 0
  var millis = 0.0
  if byte_at_or_zero(data, pos) == 58 {
    pos += 1
    let second_opt = read_fixed_int(data, pos, 2, 0, 59)
    if second_opt == null { return parse_fail(input) }
    second_value = second_opt ?? 0
    pos += 2
    if byte_at_or_zero(data, pos) == 46 and is_digit(byte_at_or_zero(data, pos + 1)) {
      pos += 1
      var scale = 1.0
      while is_digit(byte_at_or_zero(data, pos)) {
        millis = millis * 10.0 + (byte_at_or_zero(data, pos) - 48).float()
        scale *= 10.0
        pos += 1
      }
      millis = millis / scale
      if millis > 0.999 { millis = 0.999 }
    }
  }
  if hour == 24 and (minute != 0 or second_value != 0 or millis != 0.0) {
    return parse_fail(input)
  }
  var state = input
  state.valid_jd = false
  state.raw_s = false
  state.valid_hms = true
  state.hour = hour
  state.minute = minute
  state.second = second_value.float() + millis
  let tz_result = parse_timezone(data, pos)
  if !tz_result.ok { return parse_fail(input) }
  state.tz = tz_result.tz
  parse_ok(state)
}

pure parse_yyyy_mm_dd(data: Bytes, input: DateTime) -> ParseOutcome {
  var pos = 0
  var negative = false
  if byte_at_or_zero(data, 0) == 45 {
    negative = true
    pos = 1
  }
  let year_opt = read_fixed_int(data, pos, 4, 0, 9999)
  if year_opt == null { return parse_fail(input) }
  if byte_at_or_zero(data, pos + 4) != 45 { return parse_fail(input) }
  let month_opt = read_fixed_int(data, pos + 5, 2, 1, 12)
  if month_opt == null { return parse_fail(input) }
  if byte_at_or_zero(data, pos + 7) != 45 { return parse_fail(input) }
  let day_opt = read_fixed_int(data, pos + 8, 2, 1, 31)
  if day_opt == null { return parse_fail(input) }
  var year = year_opt ?? 0
  var month = month_opt ?? 0
  var day = day_opt ?? 0
  pos += 10
  while number.is_space(byte_at_or_zero(data, pos)) or byte_at_or_zero(data, pos) == 84 {
    pos += 1
  }
  var state = input
  let time_result = parse_hh_mm_ss(data, pos, input)
  if time_result.ok {
    state = time_result.state
    if state.hour == 24 {
      let max_day = days_in_month(year, month)
      state.hour = 0
      day += 1
      if day > max_day {
        day -= max_day
        month += 1
        if month > 12 {
          month = 1
          year += 1
        }
      }
    }
  } else if byte_at_or_zero(data, pos) == 0 {
    state.valid_hms = false
  } else {
    return parse_fail(input)
  }
  state.valid_jd = false
  state.valid_ymd = true
  state.year = if negative { 0 - year } else { year }
  state.month = month
  state.day = day
  state = compute_floor(state)
  if state.tz != 0 {
    state = compute_jd(state)
  }
  parse_ok(state)
}

pure parse_date_or_time(data: Bytes, now_ms: Int, input: DateTime) -> ParseOutcome {
  let ymd_result = parse_yyyy_mm_dd(data, input)
  if ymd_result.ok { return ymd_result }
  let hms_result = parse_hh_mm_ss(data, 0, input)
  if hms_result.ok { return hms_result }
  if equals_ci(data, "now") {
    return set_date_time_to_current(input, now_ms)
  }
  let scan = number.parse_real_text(data)
  if scan.code > 0 {
    return parse_ok(set_raw_date_number(input, scan.value))
  }
  if equals_ci(data, "subsec") or equals_ci(data, "subsecond") {
    var p = input
    p.use_subsec = true
    return set_date_time_to_current(p, now_ms)
  }
  parse_fail(input)
}

pure probe_hm(data: Bytes, start: Int) -> Bool {
  let hour_opt = read_fixed_int(data, start, 2, 0, 24)
  if hour_opt == null { return false }
  if byte_at_or_zero(data, start + 2) != 58 { return false }
  let minute_opt = read_fixed_int(data, start + 3, 2, 0, 59)
  minute_opt != null
}

pure parse_numeric_modifier(data: Bytes, input: DateTime) -> ModifierOutcome {
  let z0 = byte_at_or_zero(data, 0)
  var n = 1
  while byte_at_or_zero(data, n) != 0 {
    let ch = byte_at_or_zero(data, n)
    if ch == 58 { break }
    if number.is_space(ch) { break }
    if ch == 45 {
      var known_date = false
      if n == 5 and read_fixed_int(data, 1, 4, 0, 9999) != null { known_date = true }
      if n == 6 and read_fixed_int(data, 1, 5, 0, 14712) != null { known_date = true }
      if known_date { break }
    }
    n += 1
  }
  let copy_scan = number.parse_real_text(data[..n])
  if copy_scan.code <= 0 { return fail_outcome(input) }
  let r = copy_scan.value
  var modified = input
  var z2_start = 0
  var z2_n = n
  if byte_at_or_zero(data, n) == 45 {
    if z0 != 43 and z0 != 45 { return fail_outcome(input) }
    var y_delta = 0
    var m_delta = 0
    var d_delta = 0
    var tail_pos = 0
    if n == 5 {
      let y_opt = read_fixed_int(data, 1, 4, 0, 9999)
      if y_opt == null or byte_at_or_zero(data, 5) != 45 { return fail_outcome(input) }
      let m_opt = read_fixed_int(data, 6, 2, 0, 12)
      if m_opt == null or byte_at_or_zero(data, 8) != 45 { return fail_outcome(input) }
      let d_opt = read_fixed_int(data, 9, 2, 0, 31)
      if d_opt == null { return fail_outcome(input) }
      y_delta = y_opt ?? 0
      m_delta = m_opt ?? 0
      d_delta = d_opt ?? 0
      tail_pos = 11
    } else {
      if n != 6 { return fail_outcome(input) }
      let y_opt = read_fixed_int(data, 1, 5, 0, 14712)
      if y_opt == null or byte_at_or_zero(data, 6) != 45 { return fail_outcome(input) }
      let m_opt = read_fixed_int(data, 7, 2, 0, 12)
      if m_opt == null or byte_at_or_zero(data, 9) != 45 { return fail_outcome(input) }
      let d_opt = read_fixed_int(data, 10, 2, 0, 31)
      if d_opt == null { return fail_outcome(input) }
      y_delta = y_opt ?? 0
      m_delta = m_opt ?? 0
      d_delta = d_opt ?? 0
      tail_pos = 12
    }
    if m_delta >= 12 or d_delta >= 31 { return fail_outcome(input) }
    var p = compute_ymd_hms(input)
    p.valid_jd = false
    var day_delta = d_delta
    if z0 == 45 {
      p.year -= y_delta
      p.month -= m_delta
      day_delta = 0 - d_delta
    } else {
      p.year += y_delta
      p.month += m_delta
    }
    let shift = if p.month > 0 { (p.month - 1) / 12 } else { (p.month - 12) / 12 }
    p.year += shift
    p.month -= shift * 12
    p = compute_floor(p)
    p = compute_jd(p)
    p.valid_hms = false
    p.valid_ymd = false
    p.i_jd += day_delta * 86400000
    modified = p
    if tail_pos >= data.len() {
      return ok_outcome(modified)
    }
    if !number.is_space(byte_at_or_zero(data, tail_pos)) or !probe_hm(data, tail_pos + 1) {
      return fail_outcome(input)
    }
    z2_start = tail_pos + 1
    z2_n = 2
  }
  if byte_at_or_zero(data, z2_start + z2_n) == 58 {
    var time_start = z2_start
    if !is_digit(byte_at_or_zero(data, time_start)) { time_start += 1 }
    let time_result = parse_hh_mm_ss(data, time_start, empty_date())
    if !time_result.ok { return fail_outcome(input) }
    var tx = compute_jd(time_result.state)
    tx.i_jd -= 43200000
    let day_shift = tx.i_jd / 86400000
    tx.i_jd -= day_shift * 86400000
    if z0 == 45 { tx.i_jd = 0 - tx.i_jd }
    var p = compute_jd(modified)
    p = clear_ymd_hms_tz(p)
    p.i_jd += tx.i_jd
    return ok_outcome(p)
  }
  var unit_start = n
  while number.is_space(byte_at_or_zero(data, unit_start)) { unit_start += 1 }
  let unit_len = data.len() - unit_start
  if unit_len < 3 or unit_len > 10 { return fail_outcome(input) }
  var match_len = unit_len
  if ascii_lower(byte_at_or_zero(data, unit_start + unit_len - 1)) == 115 {
    match_len -= 1
  }
  var p = compute_jd(input)
  let rounder = if r < 0.0 { -0.5 } else { 0.5 }
  p.n_floor = 0
  if match_len == 6 and prefix_ci(data, unit_start, "second") and r > -SECONDS_LIMIT and r < SECONDS_LIMIT {
    p.i_jd += number.real_to_integer(r * 1000.0 * 1.0 + rounder)
    p = clear_ymd_hms_tz(p)
    return ok_outcome(p)
  }
  if match_len == 6 and prefix_ci(data, unit_start, "minute") and r > -MINUTES_LIMIT and r < MINUTES_LIMIT {
    p.i_jd += number.real_to_integer(r * 1000.0 * 60.0 + rounder)
    p = clear_ymd_hms_tz(p)
    return ok_outcome(p)
  }
  if match_len == 4 and prefix_ci(data, unit_start, "hour") and r > -HOURS_LIMIT and r < HOURS_LIMIT {
    p.i_jd += number.real_to_integer(r * 1000.0 * 3600.0 + rounder)
    p = clear_ymd_hms_tz(p)
    return ok_outcome(p)
  }
  if match_len == 3 and prefix_ci(data, unit_start, "day") and r > -DAYS_LIMIT and r < DAYS_LIMIT {
    p.i_jd += number.real_to_integer(r * 1000.0 * 86400.0 + rounder)
    p = clear_ymd_hms_tz(p)
    return ok_outcome(p)
  }
  if match_len == 5 and prefix_ci(data, unit_start, "month") and r > -MONTHS_LIMIT and r < MONTHS_LIMIT {
    p = compute_ymd_hms(p)
    let int_part = number.real_to_integer(r)
    p.month += int_part
    let shift = if p.month > 0 { (p.month - 1) / 12 } else { (p.month - 12) / 12 }
    p.year += shift
    p.month -= shift * 12
    p = compute_floor(p)
    p.valid_jd = false
    let remainder = r - int_part.float()
    p = compute_jd(p)
    p.i_jd += number.real_to_integer(remainder * 1000.0 * 2592000.0 + rounder)
    p = clear_ymd_hms_tz(p)
    return ok_outcome(p)
  }
  if match_len == 4 and prefix_ci(data, unit_start, "year") and r > -YEARS_LIMIT and r < YEARS_LIMIT {
    p = compute_ymd_hms(p)
    let int_part = number.real_to_integer(r)
    p.year += int_part
    p = compute_floor(p)
    p.valid_jd = false
    let remainder = r - int_part.float()
    p = compute_jd(p)
    p.i_jd += number.real_to_integer(remainder * 1000.0 * 31536000.0 + rounder)
    p = clear_ymd_hms_tz(p)
    return ok_outcome(p)
  }
  fail_outcome(input)
}

pure parse_modifier(data: Bytes, idx: Int, input: DateTime) -> Result[ModifierOutcome, failure.DbError] {
  let first = ascii_lower(byte_at_or_zero(data, 0))
  if first == 97 {
    if !equals_ci(data, "auto") { return Ok(fail_outcome(input)) }
    if idx > 1 { return Ok(fail_outcome(input)) }
    return Ok(ok_outcome(auto_adjust_date(input)))
  }
  if first == 99 {
    if !equals_ci(data, "ceiling") { return Ok(fail_outcome(input)) }
    var p = compute_jd(input)
    p = clear_ymd_hms_tz(p)
    p.n_floor = 0
    return Ok(ok_outcome(p))
  }
  if first == 101 {
    if !prefix_ci(data, 0, "end of ") { return Ok(fail_outcome(input)) }
    if !input.valid_jd and !input.valid_ymd and !input.valid_hms { return Ok(fail_outcome(input)) }
    var p = compute_ymd(input)
    p.valid_hms = true
    p.hour = 23
    p.minute = 59
    p.second = 59.999
    p.raw_s = false
    p.tz = 0
    p.valid_jd = false
    if suffix_equals_ci(data, 7, "month") {
      p.day = 1
      p.month += 1
      if p.month > 12 {
        p.year += 1
        p.month = 1
      }
      p = compute_floor(p)
      p = compute_jd(p)
      p.i_jd -= (p.n_floor + 1) * 86400000
      p = clear_ymd_hms_tz(p)
      return Ok(ok_outcome(p))
    }
    if suffix_equals_ci(data, 7, "year") {
      p.month = 12
      p.day = 31
      return Ok(ok_outcome(p))
    }
    if suffix_equals_ci(data, 7, "day") {
      return Ok(ok_outcome(p))
    }
    return Ok(fail_outcome(input))
  }
  if first == 102 {
    if !equals_ci(data, "floor") { return Ok(fail_outcome(input)) }
    var p = compute_jd(input)
    p.i_jd -= p.n_floor * 86400000
    p = clear_ymd_hms_tz(p)
    return Ok(ok_outcome(p))
  }
  if first == 106 {
    if equals_ci(data, "julianday") {
      if idx > 1 { return Ok(fail_outcome(input)) }
      if input.valid_jd and input.raw_s {
        var p = input
        p.raw_s = false
        return Ok(ok_outcome(p))
      }
    }
    return Ok(fail_outcome(input))
  }
  if first == 108 {
    if equals_ci(data, "localtime") {
      return Err(failure.DbError.Unsupported(feature: "date modifier", message: "localtime modifier depends on the host timezone and is not supported"))
    }
    return Ok(fail_outcome(input))
  }
  if first == 117 {
    if equals_ci(data, "unixepoch") {
      if input.raw_s {
        if idx > 1 { return Ok(fail_outcome(input)) }
        let raw_ms = input.second * 1000.0 + EPOCH_JULIAN_MS.float()
        if raw_ms >= 0.0 and raw_ms < 464269060800000.0 {
          var p = clear_ymd_hms_tz(input)
          p.i_jd = number.real_to_integer(raw_ms + 0.5)
          p.valid_jd = true
          p.raw_s = false
          return Ok(ok_outcome(p))
        }
      }
      return Ok(fail_outcome(input))
    }
    if equals_ci(data, "utc") {
      return Err(failure.DbError.Unsupported(feature: "date modifier", message: "utc modifier depends on the host timezone and is not supported"))
    }
    return Ok(fail_outcome(input))
  }
  if first == 119 {
    if !prefix_ci(data, 0, "weekday ") { return Ok(fail_outcome(input)) }
    let tail = if data.len() > 8 { data[8..] } else { b"" }
    let scan = number.parse_real_text(tail)
    if scan.code > 0 and scan.value >= -6.0 and scan.value <= 6.0 {
      let target_value = number.real_to_integer(scan.value)
      if number.real_same_as_integer(scan.value, target_value) {
        var p = compute_ymd_hms(input)
        p.tz = 0
        p.valid_jd = false
        p = compute_jd(p)
        var z = ((p.i_jd + 129600000) / 86400000) % 7
        var target = target_value
        if target < 0 { target = 0 - target }
        if z != target {
          if z > target { z -= 7 }
          p.i_jd += (target - z) * 86400000
          if contains_byte(data, 8, 45) { p.i_jd -= 7 * 86400000 }
        }
        p = clear_ymd_hms_tz(p)
        return Ok(ok_outcome(p))
      }
    }
    return Ok(fail_outcome(input))
  }
  if first == 115 {
    if !prefix_ci(data, 0, "start of ") {
      if equals_ci(data, "subsec") or equals_ci(data, "subsecond") {
        var p = input
        p.use_subsec = true
        return Ok(ok_outcome(p))
      }
      return Ok(fail_outcome(input))
    }
    if !input.valid_jd and !input.valid_ymd and !input.valid_hms { return Ok(fail_outcome(input)) }
    var p = compute_ymd(input)
    p.valid_hms = true
    p.hour = 0
    p.minute = 0
    p.second = 0.0
    p.raw_s = false
    p.tz = 0
    p.valid_jd = false
    if suffix_equals_ci(data, 9, "month") {
      p.day = 1
      return Ok(ok_outcome(p))
    }
    if suffix_equals_ci(data, 9, "year") {
      p.month = 1
      p.day = 1
      return Ok(ok_outcome(p))
    }
    if suffix_equals_ci(data, 9, "day") {
      return Ok(ok_outcome(p))
    }
    return Ok(fail_outcome(input))
  }
  if first == 43 or first == 45 or (first >= 48 and first <= 57) {
    return Ok(parse_numeric_modifier(data, input))
  }
  Ok(fail_outcome(input))
}

pure value_text(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => number.integer_text(integer),
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data,
      else => null
    },
    value.SqlText(data) => data,
    value.SqlBlob(data) => data
  }
}

pure prepare_is_date(values: List[value.Value], now_ms: Int) -> Result[DateTime?, failure.DbError] {
  var state = empty_date()
  if values.len() == 0 {
    let current = set_date_time_to_current(state, now_ms)
    if current.ok { return Ok(current.state) }
    return Ok(null)
  }
  let first = values[0]
  match first {
    value.SqlNull => { return Ok(null) }
    value.SqlInt(integer) => { state = set_raw_date_number(state, integer.float()) }
    value.SqlReal(real_value) => { state = set_raw_date_number(state, real_value) }
    value.SqlText(data) => {
      let parsed = parse_date_or_time(c_string(data), now_ms, state)
      if !parsed.ok { return Ok(null) }
      state = parsed.state
    }
    value.SqlBlob(data) => {
      let parsed = parse_date_or_time(c_string(data), now_ms, state)
      if !parsed.ok { return Ok(null) }
      state = parsed.state
    }
  }
  var mi = 1
  while mi < values.len() {
    let text_opt = value_text(values[mi])
    if text_opt == null { return Ok(null) }
    let data = c_string(text_opt ?? b"")
    let outcome = parse_modifier(data, mi, state)?
    if !outcome.ok { return Ok(null) }
    state = outcome.state
    mi += 1
  }
  state = compute_jd(state)
  if state.is_error or !valid_julian_day(state.i_jd) {
    return Ok(null)
  }
  if values.len() == 1 and state.valid_ymd and state.day > 28 {
    state.valid_ymd = false
  }
  Ok(state)
}

pure append_byte(target: List[Int], byte: Int) -> List[Int] {
  var result = target
  result += [byte]
  result
}

pure append_range(target: List[Int], data: Bytes, start: Int, count: Int) -> List[Int] {
  var result = target
  var i = 0
  while i < count {
    result += [data.byte_at(start + i) ?? 0]
    i += 1
  }
  result
}

pure append_str(target: List[Int], text_value: Str) -> List[Int] {
  let data = bytes.from_text(text_value)
  append_range(target, data, 0, data.len())
}

pure append_int_width(target: List[Int], value_in: Int, width: Int, pad: Int) -> List[Int] {
  var result = target
  let negative = value_in < 0
  var magnitude = value_in
  if negative { magnitude = 0 - magnitude }
  let digits = bytes.from_text(f"{magnitude}")
  let sign_len = if negative { 1 } else { 0 }
  var padding = width - sign_len - digits.len()
  if padding < 0 { padding = 0 }
  if pad == 32 {
    var i = 0
    while i < padding {
      result += [32]
      i += 1
    }
    if negative { result += [45] }
  } else {
    if negative { result += [45] }
    var j = 0
    while j < padding {
      result += [pad]
      j += 1
    }
  }
  let count = digits.len()
  var k = 0
  while k < count {
    result += [digits.byte_at(k) ?? 0]
    k += 1
  }
  result
}

pure append_fixed3(target: List[Int], value_in: Float, width: Int) -> List[Int] {
  let text_value = value_in.format_number("f", 3) ?? "0.000"
  let digits = bytes.from_text(text_value)
  var result = target
  var padding = width - digits.len()
  while padding > 0 {
    result += [48]
    padding -= 1
  }
  append_range(result, digits, 0, digits.len())
}

pure append_year_absolute(target: List[Int], year: Int) -> List[Int] {
  if year < 0 {
    var result = append_byte(target, 45)
    result = append_int_width(result, 0 - year, 4, 48)
    return result
  }
  append_int_width(target, year, 4, 48)
}

pure days_after_jan01(p: DateTime) -> Int {
  var jan = p
  jan.valid_jd = false
  jan.month = 1
  jan.day = 1
  jan = compute_jd(jan)
  (p.i_jd - jan.i_jd + 43200000) / 86400000
}

pure days_after_monday(p: DateTime) -> Int {
  ((p.i_jd + 43200000) / 86400000) % 7
}

pure days_after_sunday(p: DateTime) -> Int {
  ((p.i_jd + 129600000) / 86400000) % 7
}

pure simple_function(kind: OutputKind, values: List[value.Value], now_ms: Int) -> Result[value.Value?, failure.DbError] {
  let state_opt = prepare_is_date(values, now_ms)?
  if state_opt == null { return Ok(value.SqlNull) }
  var p = state_opt ?? empty_date()
  match kind {
    OutputJulianDay => {
      p = compute_jd(p)
      let jd = p.i_jd.float() / 86400000.0
      Ok(value.SqlReal(jd))
    }
    OutputUnixEpoch => {
      p = compute_jd(p)
      if p.use_subsec {
        let seconds = (p.i_jd - EPOCH_JULIAN_MS).float() / 1000.0
        Ok(value.SqlReal(seconds))
      } else {
        Ok(value.SqlInt(p.i_jd / 1000 - 210866760000))
      }
    }
    OutputDate => {
      p = compute_ymd(p)
      var out: List[Int] = []
      out = append_year_absolute(out, p.year)
      out = append_byte(out, 45)
      out = append_int_width(out, p.month, 2, 48)
      out = append_byte(out, 45)
      out = append_int_width(out, p.day, 2, 48)
      Ok(value.SqlText(bytes.from_ints(out) ?? b""))
    }
    OutputTime => {
      p = compute_hms(p)
      var out: List[Int] = []
      out = append_int_width(out, p.hour, 2, 48)
      out = append_byte(out, 58)
      out = append_int_width(out, p.minute, 2, 48)
      out = append_byte(out, 58)
      if p.use_subsec {
        let total_ms = number.real_to_integer(1000.0 * p.second + 0.5)
        let seconds_part = total_ms / 1000
        let millis_part = total_ms % 1000
        out = append_int_width(out, seconds_part, 2, 48)
        out = append_byte(out, 46)
        out = append_int_width(out, millis_part, 3, 48)
      } else {
        let seconds_part = number.real_to_integer(p.second)
        out = append_int_width(out, seconds_part, 2, 48)
      }
      Ok(value.SqlText(bytes.from_ints(out) ?? b""))
    }
    OutputDateTime => {
      p = compute_ymd_hms(p)
      var out: List[Int] = []
      out = append_year_absolute(out, p.year)
      out = append_byte(out, 45)
      out = append_int_width(out, p.month, 2, 48)
      out = append_byte(out, 45)
      out = append_int_width(out, p.day, 2, 48)
      out = append_byte(out, 32)
      out = append_int_width(out, p.hour, 2, 48)
      out = append_byte(out, 58)
      out = append_int_width(out, p.minute, 2, 48)
      out = append_byte(out, 58)
      if p.use_subsec {
        let total_ms = number.real_to_integer(1000.0 * p.second + 0.5)
        let seconds_part = total_ms / 1000
        let millis_part = total_ms % 1000
        out = append_int_width(out, seconds_part, 2, 48)
        out = append_byte(out, 46)
        out = append_int_width(out, millis_part, 3, 48)
      } else {
        let seconds_part = number.real_to_integer(p.second)
        out = append_int_width(out, seconds_part, 2, 48)
      }
      Ok(value.SqlText(bytes.from_ints(out) ?? b""))
    }
  }
}

pure strftime_function(values: List[value.Value], now_ms: Int) -> Result[value.Value?, failure.DbError] {
  if values.len() == 0 { return Ok(value.SqlNull) }
  let fmt_opt = value_text(values[0])
  if fmt_opt == null { return Ok(value.SqlNull) }
  let fmt = c_string(fmt_opt ?? b"")
  let rest: List[value.Value] = if values.len() > 1 { values[1..] } else { [] }
  let state_opt = prepare_is_date(rest, now_ms)?
  if state_opt == null { return Ok(value.SqlNull) }
  var p = state_opt ?? empty_date()
  p = compute_jd(p)
  p = compute_ymd_hms(p)
  var out: List[Int] = []
  var i = 0
  var j = 0
  while i < fmt.len() {
    let ch = fmt.byte_at(i) ?? 0
    if ch != 37 {
      i += 1
      continue
    }
    if j < i {
      out = append_range(out, fmt, j, i - j)
    }
    i += 1
    let spec = byte_at_or_zero(fmt, i)
    j = i + 1
    if spec == 100 {
      out = append_int_width(out, p.day, 2, 48)
    } else if spec == 101 {
      out = append_int_width(out, p.day, 2, 32)
    } else if spec == 102 {
      var secs = p.second
      if secs > 59.999 { secs = 59.999 }
      out = append_fixed3(out, secs, 6)
    } else if spec == 70 {
      out = append_int_width(out, p.year, 4, 48)
      out = append_byte(out, 45)
      out = append_int_width(out, p.month, 2, 48)
      out = append_byte(out, 45)
      out = append_int_width(out, p.day, 2, 48)
    } else if spec == 71 or spec == 103 {
      var y = p
      y.i_jd += (3 - days_after_monday(p)) * 86400000
      y.valid_ymd = false
      y = compute_ymd(y)
      if spec == 103 {
        out = append_int_width(out, y.year % 100, 2, 48)
      } else {
        out = append_int_width(out, y.year, 4, 48)
      }
    } else if spec == 72 {
      out = append_int_width(out, p.hour, 2, 48)
    } else if spec == 107 {
      out = append_int_width(out, p.hour, 2, 32)
    } else if spec == 73 or spec == 108 {
      var hour12 = p.hour
      if hour12 > 12 { hour12 -= 12 }
      if hour12 == 0 { hour12 = 12 }
      if spec == 73 {
        out = append_int_width(out, hour12, 2, 48)
      } else {
        out = append_int_width(out, hour12, 2, 32)
      }
    } else if spec == 106 {
      out = append_int_width(out, days_after_jan01(p) + 1, 3, 48)
    } else if spec == 74 {
      let jd = p.i_jd.float() / 86400000.0
      let text_value = jd.format_number("g", 16) ?? "0"
      out = append_str(out, text_value)
    } else if spec == 109 {
      out = append_int_width(out, p.month, 2, 48)
    } else if spec == 77 {
      out = append_int_width(out, p.minute, 2, 48)
    } else if spec == 112 or spec == 80 {
      if p.hour >= 12 {
        if spec == 112 {
          out = append_byte(out, 80)
          out = append_byte(out, 77)
        } else {
          out = append_byte(out, 112)
          out = append_byte(out, 109)
        }
      } else {
        if spec == 112 {
          out = append_byte(out, 65)
          out = append_byte(out, 77)
        } else {
          out = append_byte(out, 97)
          out = append_byte(out, 109)
        }
      }
    } else if spec == 82 {
      out = append_int_width(out, p.hour, 2, 48)
      out = append_byte(out, 58)
      out = append_int_width(out, p.minute, 2, 48)
    } else if spec == 115 {
      if p.use_subsec {
        let seconds = (p.i_jd - EPOCH_JULIAN_MS).float() / 1000.0
        let text_value = seconds.format_number("f", 3) ?? "0.000"
        out = append_str(out, text_value)
      } else {
        let isec = p.i_jd / 1000 - 210866760000
        out = append_int_width(out, isec, 0, 32)
      }
    } else if spec == 83 {
      out = append_int_width(out, number.real_to_integer(p.second), 2, 48)
    } else if spec == 84 {
      out = append_int_width(out, p.hour, 2, 48)
      out = append_byte(out, 58)
      out = append_int_width(out, p.minute, 2, 48)
      out = append_byte(out, 58)
      out = append_int_width(out, number.real_to_integer(p.second), 2, 48)
    } else if spec == 117 or spec == 119 {
      let dow = days_after_sunday(p)
      if dow == 0 and spec == 117 {
        out = append_byte(out, 55)
      } else {
        out = append_byte(out, 48 + dow)
      }
    } else if spec == 85 {
      let week = (days_after_jan01(p) - days_after_sunday(p) + 7) / 7
      out = append_int_width(out, week, 2, 48)
    } else if spec == 86 {
      var y = p
      y.i_jd += (3 - days_after_monday(p)) * 86400000
      y.valid_ymd = false
      y = compute_ymd(y)
      let week = days_after_jan01(y) / 7 + 1
      out = append_int_width(out, week, 2, 48)
    } else if spec == 87 {
      let week = (days_after_jan01(p) - days_after_monday(p) + 7) / 7
      out = append_int_width(out, week, 2, 48)
    } else if spec == 89 {
      out = append_int_width(out, p.year, 4, 48)
    } else if spec == 37 {
      out = append_byte(out, 37)
    } else {
      return Ok(value.SqlNull)
    }
    i += 1
  }
  if j < i {
    out = append_range(out, fmt, j, i - j)
  }
  Ok(value.SqlText(bytes.from_ints(out) ?? b""))
}

pure timediff_function(values: List[value.Value], now_ms: Int) -> Result[value.Value?, failure.DbError] {
  if values.len() != 2 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function timediff()"))
  }
  let first_opt = prepare_is_date([values[0]], now_ms)?
  if first_opt == null { return Ok(value.SqlNull) }
  let second_opt = prepare_is_date([values[1]], now_ms)?
  if second_opt == null { return Ok(value.SqlNull) }
  var d1 = compute_ymd_hms(first_opt ?? empty_date())
  var d2 = compute_ymd_hms(second_opt ?? empty_date())
  var sign = "+"
  var years = 0
  var months = 0
  if d1.i_jd >= d2.i_jd {
    years = d1.year - d2.year
    if years != 0 {
      d2.year = d1.year
      d2.valid_jd = false
      d2 = compute_jd(d2)
    }
    months = d1.month - d2.month
    if months < 0 {
      years -= 1
      months += 12
    }
    if months != 0 {
      d2.month = d1.month
      d2.valid_jd = false
      d2 = compute_jd(d2)
    }
    while d1.i_jd < d2.i_jd {
      months -= 1
      if months < 0 {
        months = 11
        years -= 1
      }
      d2.month -= 1
      if d2.month < 1 {
        d2.month = 12
        d2.year -= 1
      }
      d2.valid_jd = false
      d2 = compute_jd(d2)
    }
    d1.i_jd -= d2.i_jd
    d1.i_jd += 148699540800000
  } else {
    sign = "-"
    years = d2.year - d1.year
    if years != 0 {
      d2.year = d1.year
      d2.valid_jd = false
      d2 = compute_jd(d2)
    }
    months = d2.month - d1.month
    if months < 0 {
      years -= 1
      months += 12
    }
    if months != 0 {
      d2.month = d1.month
      d2.valid_jd = false
      d2 = compute_jd(d2)
    }
    while d1.i_jd > d2.i_jd {
      months -= 1
      if months < 0 {
        months = 11
        years -= 1
      }
      d2.month += 1
      if d2.month > 12 {
        d2.month = 1
        d2.year += 1
      }
      d2.valid_jd = false
      d2 = compute_jd(d2)
    }
    d1.i_jd = d2.i_jd - d1.i_jd
    d1.i_jd += 148699540800000
  }
  d1 = compute_ymd_hms(clear_ymd_hms_tz(d1))
  let day_ms = (d1.i_jd + 43200000) % 86400000
  let minute_ms = day_ms % 60000
  var out: List[Int] = []
  out = append_str(out, sign)
  out = append_int_width(out, years, 4, 48)
  out = append_byte(out, 45)
  out = append_int_width(out, months, 2, 48)
  out = append_byte(out, 45)
  out = append_int_width(out, d1.day - 1, 2, 48)
  out = append_byte(out, 32)
  out = append_int_width(out, d1.hour, 2, 48)
  out = append_byte(out, 58)
  out = append_int_width(out, d1.minute, 2, 48)
  out = append_byte(out, 58)
  out = append_int_width(out, minute_ms / 1000, 2, 48)
  out = append_byte(out, 46)
  out = append_int_width(out, minute_ms % 1000, 3, 48)
  Ok(value.SqlText(bytes.from_ints(out) ?? b""))
}

pure parse_function(name: Str) -> FunctionKind {
  if name == "date" { return FunctionSimple(OutputDate) }
  if name == "time" { return FunctionSimple(OutputTime) }
  if name == "datetime" { return FunctionSimple(OutputDateTime) }
  if name == "julianday" { return FunctionSimple(OutputJulianDay) }
  if name == "unixepoch" { return FunctionSimple(OutputUnixEpoch) }
  if name == "strftime" { return FunctionStrftime }
  if name == "timediff" { return FunctionTimediff }
  FunctionUnknown
}

## Calls a date or time function by its lowercase name.
export proc call(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  var values: List[value.Value] = []
  for operand in args {
    values += [operand.value]
  }
  let kind = parse_function(name)
  if kind == FunctionUnknown { return Ok(null) }
  if values.len() > 1000 {
    return Err(failure.DbError.Sql(message: "too many arguments on function " + name))
  }
  match kind {
    FunctionUnknown => Ok(null),
    FunctionStrftime => strftime_function(values, facts.now_ms),
    FunctionTimediff => timediff_function(values, facts.now_ms),
    FunctionSimple(simple_kind) => simple_function(simple_kind, values, facts.now_ms)
  }
}
