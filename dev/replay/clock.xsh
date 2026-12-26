##! Deterministic clock pinning for replay scripts: rewrites wall-clock reads in SQL text to one fixed instant so the SQLite oracle and the native engine see identical values regardless of host load.
##!
##! Rewrites are case-insensitive and skip comments, single-quoted string literals (except clock time-values inside date function calls), double-quoted identifiers, backtick identifiers and bracket identifiers:
##! - 'now', 'subsec' and 'subsecond' as a time-value argument of date, time, datetime, julianday, unixepoch, strftime or timediff become '2026-01-01 00:00:00'.
##! - CURRENT_TIMESTAMP, CURRENT_TIME and CURRENT_DATE become '2026-01-01 00:00:00', '00:00:00' and '2026-01-01'.
##! - zero-argument date, time, datetime, julianday and unixepoch calls receive '2026-01-01 00:00:00' as their time-value, and a one-argument strftime call receives it as its time-value. A zero-argument strftime call is left alone because SQLite returns NULL without reading the clock.
##! Date function names preceded by table, view, index, trigger, into, exists or references are treated as object names, not calls.

## Pinned UTC instant substituted for every rewritten clock read.
export const PINNED_INSTANT = "2026-01-01 00:00:00"

## Rewritten SQL text and the number of clock reads rewritten.
export type PinResult = {text: Str, rewrites: Int}

pure is_space_byte(byte: Int) -> Bool {
  byte == 32 or byte == 9 or byte == 10 or byte == 13 or byte == 12
}

pure is_ident_byte(byte: Int) -> Bool {
  (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or byte == 95 or byte == 36 or byte >= 128
}

pure ascii_lower(text: Str) -> Str {
  var out: List[Int] = []
  for index in range(text.byte_len()) {
    let byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 {
      out += [byte + 32]
    } else {
      out += [byte]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text
  }
}

pure equals_ci(text: Str, word: Str) -> Bool {
  if text.byte_len() != word.byte_len() { return false }
  for index in range(text.byte_len()) {
    var left = text.byte_at(index) ?? 0
    if left >= 65 and left <= 90 { left += 32 }
    let right = word.byte_at(index) ?? 0
    if left != right { return false }
  }
  true
}

pure is_date_function(word: Str) -> Bool {
  word == "date" or word == "time" or word == "datetime" or word == "julianday" or word == "unixepoch" or word == "strftime" or word == "timediff"
}

pure is_blocker_word(word: Str) -> Bool {
  word == "table" or word == "view" or word == "index" or word == "trigger" or word == "into" or word == "exists" or word == "references"
}

pure time_value_position(func: Str, arg: Int) -> Bool {
  if func == "strftime" { return arg == 1 }
  if func == "timediff" { return arg == 0 or arg == 1 }
  arg == 0
}

pure skip_line_comment(text: Str, start: Int) -> Int {
  var index = start + 2
  let length = text.byte_len()
  while index < length and (text.byte_at(index) ?? 0) != 10 {
    index += 1
  }
  index
}

pure skip_block_comment(text: Str, start: Int) -> Int {
  var index = start + 2
  let length = text.byte_len()
  while index + 1 < length {
    if (text.byte_at(index) ?? 0) == 42 and (text.byte_at(index + 1) ?? 0) == 47 {
      return index + 2
    }
    index += 1
  }
  length
}

pure skip_quoted(text: Str, start: Int, quote: Int) -> Int {
  var index = start + 1
  let length = text.byte_len()
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == quote {
      if index + 1 < length and (text.byte_at(index + 1) ?? -1) == quote {
        index += 2
      } else {
        return index + 1
      }
    } else {
      index += 1
    }
  }
  length
}

pure skip_bracket(text: Str, start: Int) -> Int {
  var index = start + 1
  let length = text.byte_len()
  while index < length and (text.byte_at(index) ?? 0) != 93 {
    index += 1
  }
  if index < length { index + 1 } else { length }
}

type SavedFrame = {func: Str?, arg: Int, has_token: Bool, time_func: Str?, time_arg: Int}

## Rewrites wall-clock reads in replay SQL text to PINNED_INSTANT and reports how many reads changed.
export pure pin_clock(text: Str) -> PinResult {
  let length = text.byte_len()
  let pinned_literal = "'" + PINNED_INSTANT + "'"
  var pieces: List[Str] = []
  var start = 0
  var index = 0
  var rewrites = 0
  var cur_func: Str? = null
  var cur_arg = 0
  var cur_has_token = false
  var cur_time_func: Str? = null
  var cur_time_arg = 0
  var stack: List[SavedFrame] = []
  var pending_func: Str? = null
  var pending_blocked = false
  var prev_word = ""
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if is_space_byte(byte) {
      index += 1
      continue
    }
    if byte == 45 and index + 1 < length and (text.byte_at(index + 1) ?? 0) == 45 {
      index = skip_line_comment(text, index)
      continue
    }
    if byte == 47 and index + 1 < length and (text.byte_at(index + 1) ?? 0) == 42 {
      index = skip_block_comment(text, index)
      continue
    }
    if byte == 39 {
      let inner_start = index + 1
      let end = skip_quoted(text, index, 39)
      cur_has_token = true
      let closed = end > inner_start and (text.byte_at(end - 1) ?? -1) == 39
      if closed and cur_time_func != null {
        let func = cur_time_func ?? ""
        if time_value_position(func, cur_time_arg) {
          let inner = text.byte_slice(offset: inner_start, length: end - 1 - inner_start)
          if equals_ci(inner, "now") or equals_ci(inner, "subsec") or equals_ci(inner, "subsecond") {
            pieces += [text.byte_slice(offset: start, length: index - start), pinned_literal]
            start = end
            rewrites += 1
          }
        }
      }
      index = end
      pending_func = null
      pending_blocked = false
      prev_word = ""
      continue
    }
    if byte == 34 or byte == 96 {
      cur_has_token = true
      index = skip_quoted(text, index, byte)
      pending_func = null
      pending_blocked = false
      prev_word = ""
      continue
    }
    if byte == 91 {
      cur_has_token = true
      index = skip_bracket(text, index)
      pending_func = null
      pending_blocked = false
      prev_word = ""
      continue
    }
    if byte == 40 {
      cur_has_token = true
      stack += [SavedFrame(func: cur_func, arg: cur_arg, has_token: cur_has_token, time_func: cur_time_func, time_arg: cur_time_arg)]
      var new_func: Str? = null
      var new_time_func: Str? = cur_time_func
      var new_time_arg = cur_time_arg
      if pending_func != null and !pending_blocked {
        new_func = pending_func
        new_time_func = pending_func
        new_time_arg = 0
      }
      cur_func = new_func
      cur_arg = 0
      cur_has_token = false
      cur_time_func = new_time_func
      cur_time_arg = new_time_arg
      pending_func = null
      pending_blocked = false
      prev_word = ""
      index += 1
      continue
    }
    if byte == 41 {
      var insert: Str? = null
      if cur_func != null {
        let func = cur_func ?? ""
        if func == "strftime" {
          if cur_arg == 0 and cur_has_token { insert = ", " + pinned_literal }
        } else if func != "timediff" {
          if !cur_has_token { insert = pinned_literal }
        }
      }
      if insert != null {
        pieces += [text.byte_slice(offset: start, length: index - start), insert ?? ""]
        start = index
        rewrites += 1
      }
      if stack.len() > 0 {
        let last = stack.len() - 1
        let saved = stack[last]
        var trimmed: List[SavedFrame] = []
        for position in range(last) {
          trimmed += [stack[position]]
        }
        stack = trimmed
        cur_func = saved.func
        cur_arg = saved.arg
        cur_has_token = saved.has_token
        cur_time_func = saved.time_func
        cur_time_arg = saved.time_arg
      } else {
        cur_func = null
        cur_arg = 0
        cur_has_token = false
        cur_time_func = null
        cur_time_arg = 0
      }
      pending_func = null
      pending_blocked = false
      prev_word = ""
      index += 1
      continue
    }
    if byte == 44 {
      cur_has_token = true
      cur_arg += 1
      if cur_func != null {
        cur_time_func = cur_func
        cur_time_arg = cur_arg
      }
      pending_func = null
      pending_blocked = false
      prev_word = ""
      index += 1
      continue
    }
    if is_ident_byte(byte) {
      var end = index
      while end < length and is_ident_byte(text.byte_at(end) ?? 0) {
        end += 1
      }
      let word = ascii_lower(text.byte_slice(offset: index, length: end - index))
      cur_has_token = true
      if word == "current_timestamp" or word == "current_time" or word == "current_date" {
        if !is_blocker_word(prev_word) {
          let replacement = if word == "current_timestamp" {
            pinned_literal
          } else if word == "current_time" {
            "'00:00:00'"
          } else {
            "'2026-01-01'"
          }
          pieces += [text.byte_slice(offset: start, length: index - start), replacement]
          start = end
          rewrites += 1
          index = end
          pending_func = null
          pending_blocked = false
          prev_word = ""
          continue
        }
      }
      if is_date_function(word) {
        pending_func = word
        pending_blocked = is_blocker_word(prev_word)
      } else {
        pending_func = null
        pending_blocked = false
      }
      prev_word = word
      index = end
      continue
    }
    cur_has_token = true
    pending_func = null
    pending_blocked = false
    prev_word = ""
    index += 1
    continue
  }
  if start < length {
    pieces += [text.byte_slice(offset: start, length: length - start)]
  }
  PinResult(text: pieces.join(""), rewrites: rewrites)
}
