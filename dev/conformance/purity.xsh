##! Static purity audit for the native engine source tree.
##! XSH has no build without sqlite, so this is a static audit: it walks the
##! import graph from src and rejects reachable modules that use the sqlite
##! module, run or process forms, spawn, module.load, network modules, or
##! dynamic aliases that reach them. Imports come from parsed `xsht ast`
##! findings; executable forms come from parsed `xsht highlight` tokens so
##! comments and string literals do not count and interpolations do.

type AstFinding = {kind: Str, name: Str?, import_binding: Str?, start: Int, end: Int}
type AstDoc = {findings: List[AstFinding]}
type Highlight = {kind: Str, text: Str}
type AuditResult = {audited: Int, problems: List[Str]}
type ImportDecl = {module: Str, binding: Str, alias: Str, line: Int}

const FORBIDDEN_MODULES = ["sqlite", "net", "dns", "ssh", "process"]
const STANDARD_MODULES = ["applet", "archive", "bytes", "cli", "codec", "compression",
  "cpu", "crypto", "csv", "diff", "dns", "elf", "env", "error", "fs", "group", "hash",
  "ini", "io", "json", "linux", "map", "mime", "module", "net", "patch", "path",
  "process", "random", "regex", "set", "shlex", "sqlite", "ssh", "syntax", "system",
  "template", "test", "time", "toml", "tui", "unix", "user", "utils", "yaml"]

proc find_xsht() -> Result[Path, Str] {
  let configured = env.get("XSHT_BIN") ?? ""
  if configured != "" {
    let path = fp"{configured}"
    if path.exists() ?? false { return Ok(path) }
    return Err(f"XSHT_BIN does not exist: {configured}")
  }
  let exe_result = applet.current_exe()
  if let Ok(exe) = exe_result {
    let sibling = exe.parent() / "xsht"
    if sibling.exists() ?? false { return Ok(sibling) }
  }
  let candidates = [p".work/tools/xsht", p"../../tools/xsht"]
  for candidate in candidates {
    if candidate.exists() ?? false { return Ok(candidate) }
  }
  Err("cannot locate pinned xsht (set XSHT_BIN)")
}

proc capture(xsht: Path, argv: List[Str]) -> Result[Str, Str] {
  let command = [xsht.display()] + argv
  let launched = process.command_argv(xsht, command, timeout: 20s)
  let captured = process.capture(launched)
  var failure = ""
  var text = ""
  if let Err(error) = captured {
    failure = error.message
  }
  if let Ok(result) = captured {
    if !result.status.ok {
      let code = result.status.exit_code() ?? -1
      failure = f"xsht exited {code}: {result.stderr.decode_lossy().trim()}"
    } else if let Ok(decoded) = result.stdout.utf8() {
      text = decoded
    } else {
      failure = "xsht output is not valid UTF-8"
    }
  }
  if failure != "" { return Err(failure) }
  Ok(text)
}

proc parse_ast(xsht: Path, path: Path) -> Result[List[ImportDecl], Str] {
  let output = capture(xsht, ["ast", "--format", "json", path.display()])?
  let decoded = json.decode(output)
  if let Err(error) = decoded {
    return Err(f"xsht ast JSON failed: {error.message}")
  }
  var doc = AstDoc(findings: [])
  if let Ok(value) = decoded {
    let required = value.require(AstDoc)
    if let Err(error) = required {
      return Err(f"xsht ast JSON shape failed: {error.message}")
    }
    if let Ok(parsed) = required { doc = parsed }
  }
  let source_result = path.read_text()
  if let Err(error) = source_result {
    return Err(f"cannot read {path.display()}: {error.message}")
  }
  var source = ""
  if let Ok(value) = source_result { source = value }
  var imports: List[ImportDecl] = []
  for finding in doc.findings {
    if finding.kind != "use" { continue }
    let span = source.byte_slice(finding.start, finding.end - finding.start)
    let tokens = span.trim().fields()
    if tokens.len() < 2 or tokens[0] != "use" {
      return Err(f"{path.display()}:{finding.start}: unrecognized use declaration")
    }
    let module_name = tokens[1]
    var alias = ""
    if tokens.len() == 4 and tokens[2] == "as" {
      alias = tokens[3]
    } else if tokens.len() != 2 {
      return Err(f"{path.display()}:{finding.start}: unrecognized use declaration: {span}")
    }
    let segments = module_name.split(separator: ".")
    let binding = segments[segments.len() - 1]
    let line = line_at(source, finding.start)
    imports += [ImportDecl(module: module_name, binding: binding, alias: alias, line: line)]
  }
  Ok(imports)
}

pure line_at(text: Str, offset: Int) -> Int {
  var line = 1
  let end = if offset < text.byte_len() { offset } else { text.byte_len() }
  for index in range(end) {
    if text.byte_at(index) == 10 { line += 1 }
  }
  line
}

pure contains_name(items: List[Str], name: Str) -> Bool {
  for item in items {
    if item == name { return true }
  }
  false
}

pure identifier_start(byte: Int) -> Bool {
  (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or byte == 95
}

pure identifier_body(byte: Int) -> Bool {
  identifier_start(byte) or (byte >= 48 and byte <= 57)
}

pure tokenize_code(code: Str) -> List[Str] {
  var tokens: List[Str] = []
  var index = 0
  let length = code.byte_len()
  while index < length {
    let byte = code.byte_at(index) ?? 0
    if identifier_start(byte) {
      let start = index
      index += 1
      while index < length and identifier_body(code.byte_at(index) ?? 0) {
        index += 1
      }
      tokens += [code.byte_slice(start, index - start)]
    } else if byte == 46 or byte == 40 or byte == 41 or byte == 91 or byte == 93 or byte == 123 or byte == 125 {
      tokens += [code.byte_slice(index, 1)]
      index += 1
    } else {
      index += 1
    }
  }
  tokens
}

proc highlight_code(xsht: Path, path: Path) -> Result[Str, Str] {
  let output = capture(xsht, ["highlight", path.display()])?
  let lines = output.split("\n")
  var pieces: List[Str] = []
  for line in lines {
    if line.trim().is_empty() { continue }
    let decoded = json.decode(line)
    if let Err(error) = decoded {
      return Err(f"{path.display()}: highlight JSON failed: {error.message}")
    }
    if let Ok(value) = decoded {
      let required = value.require(Highlight)
      if let Err(error) = required {
        return Err(f"{path.display()}: highlight shape failed: {error.message}")
      }
      if let Ok(record) = required {
        let kind = record.kind
        if kind != "comment" and kind != "doc-comment" and kind != "string" and kind != "path" and kind != "regex" {
          pieces += [record.text]
        }
      }
    }
  }
  Ok(pieces.join(""))
}

proc audit_file(xsht: Path, path: Path, imports: List[ImportDecl]) -> List[Str] {
  var problems: List[Str] = []
  var forbidden_aliases: List[Str] = []
  var module_aliases: List[Str] = []
  for declaration in imports {
    if contains_name(FORBIDDEN_MODULES, declaration.module) or declaration.module.starts_with("sqlite.") {
      problems += [f"{path.display()}:{declaration.line}: imports forbidden module {declaration.module}"]
      forbidden_aliases += [declaration.binding]
      if declaration.alias != "" { forbidden_aliases += [declaration.alias] }
    } else if declaration.module == "module" {
      if declaration.alias != "" { module_aliases += [declaration.alias] }
    }
  }
  let highlighted = highlight_code(xsht, path)
  if let Err(error) = highlighted {
    problems += [f"{path.display()}: {error}"]
    return problems
  }
  var code = ""
  if let Ok(value) = highlighted { code = value }
  let tokens = tokenize_code(code)
  var i = 0
  while i < tokens.len() {
    let token = tokens[i]
    let after_dot = i > 0 and tokens[i - 1] == "."
    let next_is_dot = i + 1 < tokens.len() and tokens[i + 1] == "."
    let member = if i + 2 < tokens.len() { tokens[i + 2] } else { "" }
    if !after_dot and contains_name(FORBIDDEN_MODULES, token) {
      problems += [f"{path.display()}: uses forbidden module or namespace {token}"]
    } else if !after_dot and contains_name(forbidden_aliases, token) {
      problems += [f"{path.display()}: uses aliased forbidden module binding {token}"]
    } else if !after_dot and (token == "run" or token == "spawn") {
      problems += [f"{path.display()}: uses forbidden process form {token}"]
    } else if token == "module" and next_is_dot and member == "load" {
      problems += [f"{path.display()}: uses dynamic module.load"]
    } else if contains_name(module_aliases, token) and next_is_dot and member == "load" {
      problems += [f"{path.display()}: uses dynamic module.load through alias {token}"]
    } else if token == "unix" and next_is_dot and (member.starts_with("spawn") or member.starts_with("exec") or member.starts_with("daemon") or member.starts_with("connect")) {
      problems += [f"{path.display()}: uses dynamic process or network unix.{member}"]
    }
    i += 1
  }
  problems
}

proc resolve_import(root: Path, current: Path, module_name: Str, line: Int) -> Result[Path?, Str] {
  let segments = module_name.split(separator: ".")
  let first = segments[0]
  if contains_name(FORBIDDEN_MODULES, first) {
    return Ok(null)
  }
  if contains_name(STANDARD_MODULES, first) {
    return Ok(null)
  }
  var relative = module_name.replace(".", with: "/")
  relative = relative + ".xsh"
  let from_root = root / relative
  if from_root.exists() ?? false {
    return Ok(from_root)
  }
  let from_current = current.parent() / relative
  if from_current.exists() ?? false {
    return Ok(from_current)
  }
  Err(f"{current.display()}:{line}: unresolved import {module_name}")
}

proc audit(root: Path) -> AuditResult {
  let xsht_result = find_xsht()
  if let Err(error) = xsht_result {
    return AuditResult(audited: 0, problems: [error])
  }
  var xsht = p"xsht"
  if let Ok(path) = xsht_result { xsht = path }
  let src = root / "src"
  if !(src.exists() ?? false) {
    return AuditResult(audited: 0, problems: [f"missing source directory: {src.display()}"])
  }
  let entries = fs.walk(src, gitignore: false, hidden: true)?.collect()
  var queue: List[Path] = []
  for entry in entries {
    if entry.kind == "file" and entry.name.ends_with(".xsh") {
      queue += [entry.path]
    }
  }
  var visited: Map[Bool] = {}
  var queued: Map[Bool] = {}
  for root_file in queue {
    queued[root_file.normalize().display()] = true
  }
  var problems: List[Str] = []
  var audited = 0
  var index = 0
  while index < queue.len() {
    let path = queue[index]
    index += 1
    let key = path.normalize().display()
    if key in visited { continue }
    visited[key] = true
    audited += 1
    let parsed = parse_ast(xsht, path)
    if let Err(error) = parsed {
      problems += [error]
      continue
    }
    var imports: List[ImportDecl] = []
    if let Ok(value) = parsed { imports = value }
    problems += audit_file(xsht, path, imports)
    for declaration in imports {
      let resolved = resolve_import(root, path, declaration.module, declaration.line)
      if let Err(error) = resolved {
        problems += [error]
      }
      if let Ok(optional_path) = resolved {
        if optional_path != null {
          let imported = optional_path ?? path
          let imported_key = imported.normalize().display()
          if !(imported_key in visited) and !(imported_key in queued) {
            queued[imported_key] = true
            queue += [imported]
          }
        }
      }
    }
  }
  AuditResult(audited: audited, problems: problems)
}

let root_arg = if args.len() > 0 { args[0] } else { "." }
let root = fp"{root_arg}"
print "purity: static audit only; XSH has no build without sqlite, so this is a static audit."
let result = audit(root)
if result.problems.len() > 0 {
  for problem in result.problems {
    print f"purity: violation: {problem}"
  }
  print f"purity failed: audited={result.audited} violations={result.problems.len()}"
  exit 1
}
print f"purity passed: audited={result.audited} modules; no forbidden reachable imports or forms"
exit 0
