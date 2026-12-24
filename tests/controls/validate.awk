function is_digits(s, allow_minus,   i, start, c) {
  if (s == "") {
    return 0
  }
  start = 1
  if (allow_minus && substr(s, 1, 1) == "-") {
    if (length(s) == 1) {
      return 0
    }
    start = 2
  }
  for (i = start; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c < "0" || c > "9") {
      return 0
    }
  }
  return 1
}

function is_hex(s,   i, c) {
  if (length(s) % 2 != 0) {
    return 0
  }
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (!((c >= "0" && c <= "9") || (c >= "a" && c <= "f"))) {
      return 0
    }
  }
  return 1
}

function is_cell(s,   rest) {
  if (s == "n") {
    return 1
  }
  if (substr(s, 1, 1) == "i") {
    return is_digits(substr(s, 2), 1)
  }
  if (substr(s, 1, 1) == "f") {
    rest = substr(s, 2)
    return length(rest) == 16 && is_hex(rest)
  }
  if (substr(s, 1, 1) == "t" || substr(s, 1, 1) == "b") {
    return is_hex(substr(s, 2))
  }
  return 0
}

function reject(message) {
  printf "protocol error in %s line %d: %s\n", filename, NR, message > "/dev/stderr"
  exit 1
}

function check_cols(f, n,   i) {
  if (f[1] != "cols") {
    reject("not a cols record")
  }
  for (i = 2; i <= n; i++) {
    if (!is_hex(f[i])) {
      reject("invalid column name hex")
    }
  }
}

function check_err(f, n) {
  if (n != 4 || !is_digits(f[2], 0) || !is_digits(f[3], 0) || !is_hex(f[4])) {
    reject("invalid err record")
  }
}

BEGIN {
  state = 0
  blocks = 0
}

{
  if (index($0, "\r") != 0) {
    reject("carriage return in output")
  }
  n = split($0, f, "\t")
  tag = f[1]
  if (state == 0) {
    if (tag == "end") {
      if (n != 1) {
        reject("end takes no fields")
      }
      blocks++
      next
    }
    if (tag == "cols") {
      check_cols(f, n)
      state = 1
      next
    }
    if (tag == "err") {
      check_err(f, n)
      state = 3
      next
    }
    reject("unexpected record at block start")
  }
  if (state == 1) {
    if (tag == "row") {
      if (n < 2) {
        reject("row without cells")
      }
      for (i = 2; i <= n; i++) {
        if (!is_cell(f[i])) {
          reject("invalid result cell")
        }
      }
      next
    }
    if (tag == "done") {
      if (n != 3 || !is_digits(f[2], 0) || !is_digits(f[3], 1)) {
        reject("invalid done record")
      }
      state = 2
      next
    }
    if (tag == "err") {
      check_err(f, n)
      state = 3
      next
    }
    reject("expected row, done or err after cols")
  }
  if (state == 2) {
    if (tag == "cols") {
      check_cols(f, n)
      state = 1
      next
    }
    if (tag == "end") {
      if (n != 1) {
        reject("end takes no fields")
      }
      blocks++
      state = 0
      next
    }
    reject("expected cols or end after done")
  }
  if (state == 3) {
    if (tag == "end") {
      if (n != 1) {
        reject("end takes no fields")
      }
      blocks++
      state = 0
      next
    }
    reject("expected end after err")
  }
}

END {
  if (state != 0) {
    reject("truncated output: incomplete operation block")
  }
  if (blocks < 1) {
    reject("empty protocol stream")
  }
}
