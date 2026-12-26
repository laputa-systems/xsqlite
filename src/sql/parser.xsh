##! SQLite statement parser producing shared AST values and SQLite-style errors.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use bytes
use src.sql.token
use src.sql.expression

## Parses one SQL expression from text.
export pure parse_expression(text: Str, limits: transaction.Limits) -> Result[ast.Expr, failure.DbError] {
  expression.parse_expression(text, limits)
}

## Parses the next statement, returning null when only trivia and semicolons remain.
export pure parse_next(text: Str, limits: transaction.Limits) -> Result[ast.Parsed?, failure.DbError] {
  let base = expression.make_ctx(text, limits)?
  var p = 0
  var tok = expression.peek(base, p)
  var skip = true
  while skip and expression.is_op(tok, ";") {
    p = p + 1
    tok = expression.peek(base, p)
  }
  if tok.kind == token.Eof {
    Ok(null)
  } else if tok.kind == token.Illegal {
    Err(expression.fail_at(tok))
  } else {
    let ctx = expression.Ctx(text: base.text, toks: base.toks, limits: base.limits, start: p)
    let start_byte = tok.start
    let parsed_stmt = parse_statement(ctx, p, 1)?
    let p2 = parsed_stmt.pos
    let last_end = expression.peek(ctx, p2 - 1).end
    let term = expression.peek(ctx, p2)
    var tail = ""
    if expression.is_op(term, ";") {
      tail = text.byte_slice(offset: term.end, length: text.byte_len() - term.end)
    } else if term.kind == token.Eof {
      tail = ""
    } else {
      return Err(expression.fail_at(term))
    }
    let names = expression.param_names(ctx, ctx.start, p2)?
    let stmt_text = text.byte_slice(offset: start_byte, length: last_end - start_byte)
    let parsed = ast.Parsed(statement: parsed_stmt.value, text: stmt_text, parameter_names: names, tail: tail)
    Ok(parsed)
  }
}

pure unsupported_statement(feature: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: feature, message: feature + " is not supported")
}

pure unsupported_after(ctx: expression.Ctx, pos: Int, feature: Str) -> failure.DbError {
  let tok = expression.peek(ctx, pos)
  if tok.kind == token.Eof or expression.is_op(tok, ";") {
    failure.DbError.Unsupported(feature: feature, message: feature + " is not supported")
  } else {
    expression.fail_at(tok)
  }
}

pure ident_word(tok: token.Tok) -> Str? {
  match tok.kind {
    token.Word => if token.is_reserved_keyword(tok.text) { null } else { tok.text },
    token.Quoted(_, decoded) => decoded,
    token.StringLit(decoded) => decoded,
    else => null
  }
}

pure parse_explain(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  if expression.is_word(expression.peek(ctx, p), "query") and expression.is_word(expression.peek(ctx, p + 1), "plan") {
    p = p + 2
  }
  let first = expression.peek(ctx, p)
  if expression.is_word(first, "explain") {
    return Err(expression.fail_at(first))
  }
  match parse_statement(ctx, p, depth + 1) {
    Ok(step) => {
      let after = expression.peek(ctx, step.pos)
      if after.kind == token.Eof or expression.is_op(after, ";") {
        Err(unsupported_statement("EXPLAIN"))
      } else {
        Err(expression.fail_at(after))
      }
    },
    Err(e) => match e {
      failure.DbError.Sql {..} => Err(e),
      else => Err(unsupported_statement("EXPLAIN"))
    }
  }
}

pure parse_schema_ident(ctx: expression.Ctx, pos: Int) -> Result[expression.Step[Str], failure.DbError] {
  let tok = expression.peek(ctx, pos)
  if expression.is_word(tok, "null") {
    Ok(expression.Step(pos: pos + 1, value: ""))
  } else {
    expression.parse_ident(ctx, pos)
  }
}

pure parse_attach(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  if expression.is_word(expression.peek(ctx, p), "database") {
    p = p + 1
  }
  let target = expression.parse_expr(ctx, p, depth + 1)?
  let after_as = expression.expect_word(ctx, target.pos, "as")?
  let schema = parse_schema_ident(ctx, after_as)?
  if expression.peek(ctx, schema.pos).kind == token.Eof or expression.is_op(expression.peek(ctx, schema.pos), ";") {
    Ok(expression.Step(pos: schema.pos, value: ast.Attach(ast.AttachDatabase(file: target.value, name: schema.value))))
  } else {
    Err(expression.fail_at(expression.peek(ctx, schema.pos)))
  }
}

pure parse_detach(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  if expression.is_word(expression.peek(ctx, p), "database") {
    p = p + 1
  }
  let schema = parse_schema_ident(ctx, p)?
  if expression.peek(ctx, schema.pos).kind == token.Eof or expression.is_op(expression.peek(ctx, schema.pos), ";") {
    Ok(expression.Step(pos: schema.pos, value: ast.Detach(schema.value)))
  } else {
    Err(expression.fail_at(expression.peek(ctx, schema.pos)))
  }
}

pure parse_vacuum(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  let next = expression.peek(ctx, p)
  var schema: Str? = null
  var into: ast.Expr? = null
  if next.kind == token.Eof or expression.is_op(next, ";") {
    Ok(expression.Step(pos: p, value: ast.RunVacuum(ast.Vacuum(schema: null, into: null))))
  } else if expression.is_word(next, "into") {
    let expr = expression.parse_expr(ctx, p + 1, depth + 1)?
    into = expr.value
    p = expr.pos
    Ok(expression.Step(pos: p, value: ast.RunVacuum(ast.Vacuum(schema: null, into: into))))
  } else {
    let name = expression.parse_ident(ctx, p)?
    schema = name.value
    p = name.pos
    if expression.is_word(expression.peek(ctx, p), "into") {
      let expr = expression.parse_expr(ctx, p + 1, depth + 1)?
      into = expr.value
      p = expr.pos
    }
    Ok(expression.Step(pos: p, value: ast.RunVacuum(ast.Vacuum(schema: schema, into: into))))
  }
}

pure parse_analyze(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let _ = depth
  let p = pos + 1
  let next = expression.peek(ctx, p)
  if next.kind == token.Eof or expression.is_op(next, ";") {
    Ok(expression.Step(pos: p, value: ast.Analyze(ast.AnalyzeTarget(schema: null, name: null))))
  } else {
    let target = expression.parse_table_name(ctx, p)?
    let after = expression.peek(ctx, target.pos)
    if after.kind == token.Eof or expression.is_op(after, ";") {
      Ok(expression.Step(pos: target.pos, value: ast.Analyze(ast.AnalyzeTarget(schema: target.value.schema, name: target.value.name))))
    } else {
      Err(expression.fail_at(after))
    }
  }
}

pure parse_reindex(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let _ = depth
  let p = pos + 1
  let next = expression.peek(ctx, p)
  if next.kind == token.Eof or expression.is_op(next, ";") {
    Ok(expression.Step(pos: p, value: ast.Reindex(ast.ReindexTarget(schema: null, name: null))))
  } else {
    let target = expression.parse_table_name(ctx, p)?
    let after = expression.peek(ctx, target.pos)
    if after.kind == token.Eof or expression.is_op(after, ";") {
      Ok(expression.Step(pos: target.pos, value: ast.Reindex(ast.ReindexTarget(schema: target.value.schema, name: target.value.name))))
    } else {
      Err(expression.fail_at(after))
    }
  }
}

pure parse_begin(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  var mode = ast.BeginDeferred
  var saw_transaction = false
  var saw_mode = false
  var mode_after_transaction = false
  var go = true
  while go {
    let tok = expression.peek(ctx, p)
    if !saw_transaction and expression.is_word(tok, "transaction") {
      saw_transaction = true
      p = p + 1
    } else if !saw_mode and expression.is_word(tok, "deferred") {
      mode = ast.BeginDeferred
      saw_mode = true
      if saw_transaction {
        mode_after_transaction = true
      }
      p = p + 1
    } else if !saw_mode and expression.is_word(tok, "immediate") {
      mode = ast.BeginImmediate
      saw_mode = true
      if saw_transaction {
        mode_after_transaction = true
      }
      p = p + 1
    } else if !saw_mode and expression.is_word(tok, "exclusive") {
      mode = ast.BeginExclusive
      saw_mode = true
      if saw_transaction {
        mode_after_transaction = true
      }
      p = p + 1
    } else {
      go = false
    }
  }
  if saw_transaction and !mode_after_transaction {
    let next = expression.peek(ctx, p)
    if ident_word(next) != null and !expression.is_word(next, "deferred") and !expression.is_word(next, "immediate") and !expression.is_word(next, "exclusive") and !expression.is_word(next, "transaction") {
      p = p + 1
    }
  }
  Ok(expression.Step(pos: p, value: ast.Begin(mode)))
}

pure parse_commit(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  if expression.is_word(expression.peek(ctx, p), "transaction") {
    p = p + 1
    if ident_word(expression.peek(ctx, p)) != null {
      p = p + 1
    }
  }
  Ok(expression.Step(pos: p, value: ast.Commit))
}

pure parse_rollback(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos + 1
  var saw_transaction = false
  if expression.is_word(expression.peek(ctx, p), "transaction") {
    saw_transaction = true
    p = p + 1
  }
  if saw_transaction and ident_word(expression.peek(ctx, p)) != null and !expression.is_word(expression.peek(ctx, p), "to") {
    p = p + 1
  }
  if expression.is_word(expression.peek(ctx, p), "to") {
    var q = p + 1
    if expression.is_word(expression.peek(ctx, q), "savepoint") {
      q = q + 1
    }
    let name = expression.parse_ident(ctx, q)?
    Ok(expression.Step(pos: name.pos, value: ast.RollbackTo(name.value)))
  } else {
    Ok(expression.Step(pos: p, value: ast.RollbackAll))
  }
}

type ColumnStep = {pos: Int, value: ast.ColumnDef, constraint_name: Str?}
type DefaultStep = {pos: Int, value: ast.Expr, text: Str}

pure parse_conflict_clause(ctx: expression.Ctx, pos: Int) -> Result[expression.Step[ast.Conflict], failure.DbError] {
  if expression.is_word(expression.peek(ctx, pos), "on") {
    let after_conflict = expression.expect_word(ctx, pos + 1, "conflict")?
    let tok = expression.peek(ctx, after_conflict)
    let conflict = if expression.is_word(tok, "rollback") {
      ast.ConflictRollback
    } else if expression.is_word(tok, "abort") {
      ast.ConflictAbort
    } else if expression.is_word(tok, "fail") {
      ast.ConflictFail
    } else if expression.is_word(tok, "ignore") {
      ast.ConflictIgnore
    } else if expression.is_word(tok, "replace") {
      ast.ConflictReplace
    } else {
      return Err(expression.fail_at(tok))
    }
    Ok(expression.Step(pos: after_conflict + 1, value: conflict))
  } else {
    Ok(expression.Step(pos: pos, value: ast.ConflictDefault))
  }
}

pure parse_default(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[DefaultStep, failure.DbError] {
  let tok = expression.peek(ctx, pos)
  if expression.is_op(tok, "(") {
    let inside = pos + 1
    let first_inside = expression.peek(ctx, inside)
    if expression.is_word(first_inside, "select") or expression.is_word(first_inside, "with") or expression.is_word(first_inside, "values") {
      return Err(expression.fail_at(first_inside))
    }
    let expr = expression.parse_expr(ctx, inside, depth + 1)?
    let close = expression.expect_op(ctx, expr.pos, ")")?
    let first = expression.peek(ctx, inside)
    let last = expression.peek(ctx, expr.pos - 1)
    let text = ctx.text.byte_slice(offset: first.start, length: last.end - first.start)
    Ok(DefaultStep(pos: close, value: expr.value, text: text))
  } else {
    if expression.is_op(tok, "+") or expression.is_op(tok, "-") {
      let number = expression.peek(ctx, pos + 1)
      let numeric = match number.kind {
        token.IntLit(_) => true,
        token.RealLit(_) => true,
        token.HexBig => true,
        else => false
      }
      if !numeric {
        return Err(expression.fail_at(number))
      }
    } else if expression.is_op(expression.peek(ctx, pos + 1), "(") or expression.is_op(expression.peek(ctx, pos + 1), ".") {
      return Err(expression.fail_at(expression.peek(ctx, pos + 1)))
    }
    let expr = expression.parse_default_expr(ctx, pos, depth + 1)?
    let first = expression.peek(ctx, pos)
    let last = expression.peek(ctx, expr.pos - 1)
    let text = ctx.text.byte_slice(offset: first.start, length: last.end - first.start)
    Ok(DefaultStep(pos: expr.pos, value: expr.value, text: text))
  }
}

pure parse_fk_action(ctx: expression.Ctx, pos: Int) -> Result[expression.Step[ast.ForeignAction], failure.DbError] {
  let tok = expression.peek(ctx, pos)
  if expression.is_word(tok, "no") {
    let after = expression.expect_word(ctx, pos + 1, "action")?
    Ok(expression.Step(pos: after, value: ast.NoAction))
  } else if expression.is_word(tok, "restrict") {
    Ok(expression.Step(pos: pos + 1, value: ast.Restrict))
  } else if expression.is_word(tok, "set") {
    let next = expression.peek(ctx, pos + 1)
    if expression.is_word(next, "null") {
      Ok(expression.Step(pos: pos + 2, value: ast.SetNull))
    } else if expression.is_word(next, "default") {
      Ok(expression.Step(pos: pos + 2, value: ast.SetDefault))
    } else {
      Err(expression.fail_at(next))
    }
  } else if expression.is_word(tok, "cascade") {
    Ok(expression.Step(pos: pos + 1, value: ast.Cascade))
  } else {
    Err(expression.fail_at(tok))
  }
}

pure parse_references(ctx: expression.Ctx, pos: Int, depth: Int, child_columns: List[Str]) -> Result[expression.Step[ast.ForeignKey], failure.DbError] {
  let table = expression.parse_ident(ctx, pos)?
  var p = table.pos
  var parent_columns: List[Str] = []
  if expression.is_op(expression.peek(ctx, p), "(") {
    let open = expression.expect_op(ctx, p, "(")?
    let first = expression.parse_ident(ctx, open)?
    parent_columns += [first.value]
    p = first.pos
    var more = true
    while more and expression.is_op(expression.peek(ctx, p), ",") {
      let col = expression.parse_ident(ctx, p + 1)?
      parent_columns += [col.value]
      p = col.pos
    }
    p = expression.expect_op(ctx, p, ")")?
  }
  var on_delete = ast.NoAction
  var on_update = ast.NoAction
  var deferred = false
  var go = true
  while go {
    let tok = expression.peek(ctx, p)
    if expression.is_word(tok, "on") {
      let which = expression.peek(ctx, p + 1)
      if expression.is_word(which, "delete") {
        let action = parse_fk_action(ctx, p + 2)?
        on_delete = action.value
        p = action.pos
      } else if expression.is_word(which, "update") {
        let action = parse_fk_action(ctx, p + 2)?
        on_update = action.value
        p = action.pos
      } else {
        return Err(expression.fail_at(which))
      }
    } else if expression.is_word(tok, "match") {
      let ignored = expression.parse_ident(ctx, p + 1)?
      p = ignored.pos
    } else if expression.is_word(tok, "not") and expression.is_word(expression.peek(ctx, p + 1), "deferrable") {
      p = p + 2
      deferred = false
      if expression.is_word(expression.peek(ctx, p), "initially") {
        let choice = expression.peek(ctx, p + 1)
        if expression.is_word(choice, "deferred") {
          deferred = true
          p = p + 2
        } else if expression.is_word(choice, "immediate") {
          deferred = false
          p = p + 2
        } else {
          return Err(expression.fail_at(choice))
        }
      }
    } else if expression.is_word(tok, "deferrable") {
      p = p + 1
      deferred = false
      if expression.is_word(expression.peek(ctx, p), "initially") {
        let choice = expression.peek(ctx, p + 1)
        if expression.is_word(choice, "deferred") {
          deferred = true
          p = p + 2
        } else if expression.is_word(choice, "immediate") {
          deferred = false
          p = p + 2
        } else {
          return Err(expression.fail_at(choice))
        }
      }
    } else {
      go = false
    }
  }
  let fk = ast.ForeignKey(columns: child_columns, table: table.value, parent_columns: parent_columns, on_delete: on_delete, on_update: on_update, deferred: deferred)
  Ok(expression.Step(pos: p, value: fk))
}

pure type_name_token(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Word => !token.is_reserved_keyword(tok.text) and !(token.fold(tok.text) in ["left", "right", "full", "inner", "cross", "outer", "natural", "join"]),
    token.Quoted(_, _) => true,
    else => false
  }
}

pure parse_column_def(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[ColumnStep, failure.DbError] {
  let name = expression.parse_ident(ctx, pos)?
  var p = name.pos
  var type_start = -1
  var type_end = -1
  var type_go = true
  while type_go {
    let tok = expression.peek(ctx, p)
    if type_name_token(tok) {
      var generated_clause = false
      if expression.is_word(tok, "generated") {
        var q = p + 1
        if expression.is_word(expression.peek(ctx, q), "always") {
          q = q + 1
        }
        generated_clause = expression.is_word(expression.peek(ctx, q), "as")
      }
      if generated_clause {
        type_go = false
      } else {
        if type_start < 0 {
          type_start = tok.start
        }
        type_end = tok.end
        p = p + 1
      }
    } else {
      type_go = false
    }
  }
  if type_start >= 0 and expression.is_op(expression.peek(ctx, p), "(") {
    let opened = expression.expect_op(ctx, p, "(")?
    var q = opened
    var count = 0
    var more = true
    while more {
      let sign = expression.peek(ctx, q)
      if expression.is_op(sign, "+") or expression.is_op(sign, "-") {
        q = q + 1
      }
      let number = expression.peek(ctx, q)
      match number.kind {
        token.IntLit(_) => q = q + 1,
        token.RealLit(_) => q = q + 1,
        else => return Err(expression.fail_at(number))
      }
      count = count + 1
      if expression.is_op(expression.peek(ctx, q), ",") {
        if count >= 2 {
          return Err(expression.fail_at(expression.peek(ctx, q)))
        }
        q = q + 1
      } else {
        more = false
      }
    }
    let closed = expression.expect_op(ctx, q, ")")?
    type_end = expression.peek(ctx, closed - 1).end
    p = closed
  }
  var declared_type: Str? = null
  if type_start >= 0 {
    declared_type = ctx.text.byte_slice(offset: type_start, length: type_end - type_start)
  }
  var primary_key = false
  var primary_key_descending = false
  var primary_key_conflict = ast.ConflictDefault
  var autoincrement = false
  var not_null = false
  var not_null_conflict = ast.ConflictDefault
  var unique = false
  var unique_conflict = ast.ConflictDefault
  var default_value: ast.Expr? = null
  var default_text: Str? = null
  var collation: Str? = null
  var checks: List[ast.CheckRule] = []
  var constraint_name: Str? = null
  var references: ast.ForeignKey? = null
  var generated: ast.Generated? = null
  var done = false
  while !done {
    let tok = expression.peek(ctx, p)
    if expression.is_op(tok, ",") or expression.is_op(tok, ")") or expression.is_op(tok, ";") or tok.kind == token.Eof {
      done = true
    } else if expression.is_word(tok, "constraint") {
      let named = expression.parse_ident(ctx, p + 1)?
      constraint_name = named.value
      p = named.pos
    } else if expression.is_word(tok, "primary") {
      p = expression.expect_word(ctx, p + 1, "key")?
      primary_key = true
      if expression.is_word(expression.peek(ctx, p), "asc") {
        p = p + 1
      } else if expression.is_word(expression.peek(ctx, p), "desc") {
        primary_key_descending = true
        p = p + 1
      }
      let conflict = parse_conflict_clause(ctx, p)?
      primary_key_conflict = conflict.value
      p = conflict.pos
      if expression.is_word(expression.peek(ctx, p), "autoincrement") {
        autoincrement = true
        p = p + 1
      }
    } else if expression.is_word(tok, "not") {
      let after_null = expression.expect_word(ctx, p + 1, "null")?
      not_null = true
      let conflict = parse_conflict_clause(ctx, after_null)?
      not_null_conflict = conflict.value
      p = conflict.pos
    } else if expression.is_word(tok, "null") {
      p = p + 1
    } else if expression.is_word(tok, "unique") {
      unique = true
      let conflict = parse_conflict_clause(ctx, p + 1)?
      unique_conflict = conflict.value
      p = conflict.pos
    } else if expression.is_word(tok, "check") {
      let open = expression.expect_op(ctx, p + 1, "(")?
      let cond = expression.parse_expr(ctx, open, depth + 1)?
      let close = expression.expect_op(ctx, cond.pos, ")")?
      checks += [ast.CheckRule(name: constraint_name, expr: cond.value, source_text: expression.text_between(ctx, open - 1, cond.pos))]
      p = close
    } else if expression.is_word(tok, "default") {
      let value = parse_default(ctx, p + 1, depth)?
      default_value = value.value
      default_text = value.text
      p = value.pos
    } else if expression.is_word(tok, "collate") {
      let col = expression.parse_ident(ctx, p + 1)?
      collation = col.value
      p = col.pos
    } else if expression.is_word(tok, "references") {
      let child: List[Str] = [name.value]
      let fk = parse_references(ctx, p + 1, depth, child)?
      references = fk.value
      p = fk.pos
    } else if expression.is_word(tok, "generated") or expression.is_word(tok, "as") {
      var q = p
      if expression.is_word(tok, "generated") {
        q = p + 1
        if expression.is_word(expression.peek(ctx, q), "always") {
          q = q + 1
        }
      }
      q = expression.expect_word(ctx, q, "as")?
      let open = expression.expect_op(ctx, q, "(")?
      let expr = expression.parse_expr(ctx, open, depth + 1)?
      let close = expression.expect_op(ctx, expr.pos, ")")?
      var stored = false
      q = close
      if expression.is_word(expression.peek(ctx, q), "stored") {
        stored = true
        q = q + 1
      } else if expression.is_word(expression.peek(ctx, q), "virtual") {
        q = q + 1
      }
      generated = ast.Generated(expr: expr.value, stored: stored)
      p = q
    } else {
      return Err(expression.fail_at(tok))
    }
  }
  let col = ast.ColumnDef(name: name.value, declared_type: declared_type, primary_key: primary_key, primary_key_descending: primary_key_descending, primary_key_conflict: primary_key_conflict, autoincrement: autoincrement, not_null: not_null, not_null_conflict: not_null_conflict, unique: unique, unique_conflict: unique_conflict, default_value: default_value, default_text: default_text, collation: collation, checks: checks, references: references, generated: generated)
  Ok(ColumnStep(pos: p, value: col, constraint_name: constraint_name))
}

pure parse_ident_list(ctx: expression.Ctx, pos: Int) -> Result[expression.Step[List[Str]], failure.DbError] {
  let first = expression.parse_ident(ctx, pos)?
  var items: List[Str] = [first.value]
  var p = first.pos
  var more = true
  while more and expression.is_op(expression.peek(ctx, p), ",") {
    let item = expression.parse_ident(ctx, p + 1)?
    items += [item.value]
    p = item.pos
  }
  Ok(expression.Step(pos: p, value: items))
}

pure parse_indexed_column_list(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[List[ast.IndexedColumn]], failure.DbError] {
  let first = expression.parse_indexed_column(ctx, pos, depth)?
  var items: List[ast.IndexedColumn] = [first.value]
  var p = first.pos
  var more = true
  while more and expression.is_op(expression.peek(ctx, p), ",") {
    let item = expression.parse_indexed_column(ctx, p + 1, depth)?
    items += [item.value]
    p = item.pos
  }
  Ok(expression.Step(pos: p, value: items))
}

pure table_constraint_start(tok: token.Tok) -> Bool {
  expression.is_word(tok, "constraint") or expression.is_word(tok, "primary") or expression.is_word(tok, "unique") or expression.is_word(tok, "check") or expression.is_word(tok, "foreign")
}

pure parse_table_body(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.TableBody], failure.DbError] {
  var p = pos
  var columns: List[ast.ColumnDef] = []
  var keys: List[ast.KeyConstraint] = []
  var checks: List[ast.CheckRule] = []
  var foreign_keys: List[ast.ForeignKey] = []
  var need_item = true
  var last_was_constraint = false
  var constraint_name: Str? = null
  var done = false
  while !done {
    let tok = expression.peek(ctx, p)
    if expression.is_op(tok, ")") {
      if need_item {
        return Err(expression.fail_at(tok))
      }
      done = true
    } else if tok.kind == token.Eof {
      return Err(expression.fail_at(tok))
    } else {
      if table_constraint_start(tok) {
        last_was_constraint = true
        var q = p
        if expression.is_word(tok, "constraint") {
          let named = expression.parse_ident(ctx, p + 1)?
          constraint_name = named.value
          q = named.pos
        }
        let head = expression.peek(ctx, q)
        if expression.is_op(head, ")") or expression.is_op(head, ",") {
          return Err(failure.DbError.Unsupported(feature: "constraint without kind", message: "a table constraint without a kind cannot be represented"))
        }
        if expression.is_word(head, "primary") or expression.is_word(head, "unique") {
          let is_primary = expression.is_word(head, "primary")
          let after_key = if is_primary {
            expression.expect_word(ctx, q + 1, "key")?
          } else {
            q + 1
          }
          let open = expression.expect_op(ctx, after_key, "(")?
          let cols = parse_indexed_column_list(ctx, open, depth)?
          let close = expression.expect_op(ctx, cols.pos, ")")?
          let conflict = parse_conflict_clause(ctx, close)?
          keys += [ast.KeyConstraint(name: constraint_name, primary: is_primary, columns: cols.value, conflict: conflict.value)]
          p = conflict.pos
        } else if expression.is_word(head, "check") {
          let open = expression.expect_op(ctx, q + 1, "(")?
          let cond = expression.parse_expr(ctx, open, depth)?
          let close = expression.expect_op(ctx, cond.pos, ")")?
          checks += [ast.CheckRule(name: constraint_name, expr: cond.value, source_text: expression.text_between(ctx, open - 1, cond.pos))]
          p = close
        } else if expression.is_word(head, "foreign") {
          let after_key = expression.expect_word(ctx, q + 1, "key")?
          let open = expression.expect_op(ctx, after_key, "(")?
          let cols = parse_ident_list(ctx, open)?
          let close = expression.expect_op(ctx, cols.pos, ")")?
          let after_refs = expression.expect_word(ctx, close, "references")?
          let fk = parse_references(ctx, after_refs, depth, cols.value)?
          foreign_keys += [fk.value]
          p = fk.pos
        } else {
          return Err(expression.fail_at(head))
        }
      } else {
        last_was_constraint = false
        let col = parse_column_def(ctx, p, depth)?
        columns += [col.value]
        if columns.len() > ctx.limits.columns {
          return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
        }
        p = col.pos
        constraint_name = col.constraint_name
      }
      need_item = false
      let next = expression.peek(ctx, p)
      if expression.is_op(next, ",") {
        p = p + 1
        need_item = true
        if last_was_constraint {
          constraint_name = null
        }
      } else if expression.is_op(next, ")") {
        done = true
      } else if !(last_was_constraint and table_constraint_start(next)) {
        return Err(expression.fail_at(next))
      }
    }
  }
  let body = ast.TableBody(columns: columns, keys: keys, checks: checks, foreign_keys: foreign_keys, strict: false, without_rowid: false)
  Ok(expression.Step(pos: p, value: body))
}

pure parse_create_table(ctx: expression.Ctx, pos: Int, depth: Int, temporary: Bool) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = expression.expect_word(ctx, pos, "table")?
  var if_not_exists = false
  if expression.is_word(expression.peek(ctx, p), "if") {
    p = expression.expect_word(ctx, p + 1, "not")?
    p = expression.expect_word(ctx, p, "exists")?
    if_not_exists = true
  }
  let name = expression.parse_table_name(ctx, p)?
  p = name.pos
  if expression.is_word(expression.peek(ctx, p), "as") {
    let query = expression.parse_select(ctx, p + 1, depth + 1, null)?
    let table = ast.CreateTable(name: name.value, temporary: temporary, if_not_exists: if_not_exists, definition: ast.DefineSelect(query.value))
    Ok(expression.Step(pos: query.pos, value: ast.MakeTable(table)))
  } else {
    let open = expression.expect_op(ctx, p, "(")?
    let body = parse_table_body(ctx, open, depth)?
    let close = expression.expect_op(ctx, body.pos, ")")?
    var q = close
    var strict = false
    var without_rowid = false
    var more = true
    while more {
      let tok = expression.peek(ctx, q)
      if expression.is_word(tok, "without") {
        q = expression.expect_word(ctx, q + 1, "rowid")?
        without_rowid = true
      } else if expression.is_word(tok, "strict") {
        q = q + 1
        strict = true
      } else {
        more = false
      }
      if more {
        if expression.is_op(expression.peek(ctx, q), ",") {
          q = q + 1
          let next_opt = expression.peek(ctx, q)
          if !expression.is_word(next_opt, "without") and !expression.is_word(next_opt, "strict") {
            if next_opt.kind == token.Word {
              return Err(failure.DbError.Sql(message: "unknown table option: " + next_opt.text))
            } else {
              return Err(expression.fail_at(next_opt))
            }
          }
        } else {
          more = false
        }
      }
    }
    let table_body = ast.TableBody(columns: body.value.columns, keys: body.value.keys, checks: body.value.checks, foreign_keys: body.value.foreign_keys, strict: strict, without_rowid: without_rowid)
    let table = ast.CreateTable(name: name.value, temporary: temporary, if_not_exists: if_not_exists, definition: ast.DefineColumns(table_body))
    Ok(expression.Step(pos: q, value: ast.MakeTable(table)))
  }
}

pure parse_create_index(ctx: expression.Ctx, pos: Int, depth: Int, unique: Bool) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_index = expression.expect_word(ctx, pos, "index")?
  var p = after_index
  var if_not_exists = false
  if expression.is_word(expression.peek(ctx, p), "if") {
    p = expression.expect_word(ctx, p + 1, "not")?
    p = expression.expect_word(ctx, p, "exists")?
    if_not_exists = true
  }
  let index_name = expression.parse_table_name(ctx, p)?
  p = expression.expect_word(ctx, index_name.pos, "on")?
  let table_name = expression.parse_ident(ctx, p)?
  p = table_name.pos
  let open = expression.expect_op(ctx, p, "(")?
  let cols = parse_indexed_column_list(ctx, open, depth)?
  let close = expression.expect_op(ctx, cols.pos, ")")?
  var filter: ast.Expr? = null
  var q = close
  if expression.is_word(expression.peek(ctx, q), "where") {
    let cond = expression.parse_expr(ctx, q + 1, depth)?
    filter = cond.value
    q = cond.pos
  }
  let index = ast.CreateIndex(name: index_name.value, unique: unique, if_not_exists: if_not_exists, table: table_name.value, columns: cols.value, filter: filter)
  Ok(expression.Step(pos: q, value: ast.MakeIndex(index)))
}

pure parse_create_view(ctx: expression.Ctx, pos: Int, depth: Int, temporary: Bool) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_view = expression.expect_word(ctx, pos, "view")?
  var p = after_view
  var if_not_exists = false
  if expression.is_word(expression.peek(ctx, p), "if") {
    p = expression.expect_word(ctx, p + 1, "not")?
    p = expression.expect_word(ctx, p, "exists")?
    if_not_exists = true
  }
  let name = expression.parse_table_name(ctx, p)?
  p = name.pos
  var columns: List[Str] = []
  if expression.is_op(expression.peek(ctx, p), "(") {
    let open = expression.expect_op(ctx, p, "(")?
    let listed = parse_ident_list(ctx, open)?
    columns = listed.value
    p = expression.expect_op(ctx, listed.pos, ")")?
  }
  let after_as = expression.expect_word(ctx, p, "as")?
  let query = expression.parse_select(ctx, after_as, depth, null)?
  let view = ast.CreateView(name: name.value, temporary: temporary, if_not_exists: if_not_exists, columns: columns, select: query.value)
  Ok(expression.Step(pos: query.pos, value: ast.MakeView(view)))
}

pure parse_trigger_event(ctx: expression.Ctx, pos: Int) -> Result[expression.Step[ast.TriggerEvent], failure.DbError] {
  let tok = expression.peek(ctx, pos)
  if expression.is_word(tok, "insert") {
    Ok(expression.Step(pos: pos + 1, value: ast.OnInsert))
  } else if expression.is_word(tok, "delete") {
    Ok(expression.Step(pos: pos + 1, value: ast.OnDelete))
  } else if expression.is_word(tok, "update") {
    var p = pos + 1
    var columns: List[Str] = []
    if expression.is_word(expression.peek(ctx, p), "of") {
      let open = p + 1
      let listed = parse_ident_list(ctx, open)?
      columns = listed.value
      p = listed.pos
    }
    Ok(expression.Step(pos: p, value: ast.OnUpdate(columns)))
  } else {
    Err(expression.fail_at(tok))
  }
}

type TriggerBodyStep = {pos: Int, value: List[ast.Statement]}

pure parse_trigger_body(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[TriggerBodyStep, failure.DbError] {
  let begin = expression.expect_word(ctx, pos, "begin")?
  var p = begin
  var statements: List[ast.Statement] = []
  var done = false
  while !done {
    let tok = expression.peek(ctx, p)
    if expression.is_word(tok, "end") {
      if statements.len() == 0 {
        return Err(expression.fail_at(tok))
      }
      done = true
    } else if tok.kind == token.Eof {
      return Err(expression.fail_at(tok))
    } else if expression.is_word(tok, "select") or expression.is_word(tok, "values") or expression.is_word(tok, "with") or expression.is_word(tok, "insert") or expression.is_word(tok, "replace") or expression.is_word(tok, "update") or expression.is_word(tok, "delete") {
      let step = parse_statement(ctx, p, depth + 1)?
      statements += [step.value]
      let next = expression.peek(ctx, step.pos)
      if expression.is_op(next, ";") {
        p = step.pos + 1
      } else if expression.is_word(next, "end") {
        return Err(failure.DbError.Sql(message: "incomplete input"))
      } else {
        return Err(expression.fail_at(next))
      }
    } else {
      return Err(expression.fail_at(tok))
    }
  }
  let after_end = expression.expect_word(ctx, p, "end")?
  Ok(TriggerBodyStep(pos: after_end, value: statements))
}

pure parse_create_trigger(ctx: expression.Ctx, pos: Int, depth: Int, temporary: Bool) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_trigger = expression.expect_word(ctx, pos, "trigger")?
  var p = after_trigger
  var if_not_exists = false
  if expression.is_word(expression.peek(ctx, p), "if") {
    p = expression.expect_word(ctx, p + 1, "not")?
    p = expression.expect_word(ctx, p, "exists")?
    if_not_exists = true
  }
  let name = expression.parse_table_name(ctx, p)?
  p = name.pos
  var time = ast.Before
  let tok = expression.peek(ctx, p)
  if expression.is_word(tok, "before") {
    p = p + 1
  } else if expression.is_word(tok, "after") {
    time = ast.After
    p = p + 1
  } else if expression.is_word(tok, "instead") {
    p = expression.expect_word(ctx, p + 1, "of")?
    time = ast.InsteadOf
  }
  let event = parse_trigger_event(ctx, p)?
  p = expression.expect_word(ctx, event.pos, "on")?
  let table = expression.parse_table_name(ctx, p)?
  p = table.pos
  if expression.is_word(expression.peek(ctx, p), "for") {
    p = expression.expect_word(ctx, p + 1, "each")?
    p = expression.expect_word(ctx, p, "row")?
  }
  var condition: ast.Expr? = null
  if expression.is_word(expression.peek(ctx, p), "when") {
    let cond = expression.parse_expr(ctx, p + 1, depth)?
    condition = cond.value
    p = cond.pos
  }
  let body = parse_trigger_body(ctx, p, depth)?
  let trig = ast.CreateTrigger(name: name.value, temporary: temporary, if_not_exists: if_not_exists, time: time, event: event.value, table: table.value, condition: condition, body: body.value)
  Ok(expression.Step(pos: body.pos, value: ast.MakeTrigger(trig)))
}

pure parse_create_virtual(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_virtual = expression.expect_word(ctx, pos, "virtual")?
  let after_table = expression.expect_word(ctx, after_virtual, "table")?
  var p = after_table
  var if_not_exists = false
  if expression.is_word(expression.peek(ctx, p), "if") {
    p = expression.expect_word(ctx, p + 1, "not")?
    p = expression.expect_word(ctx, p, "exists")?
    if_not_exists = true
  }
  let name = expression.parse_table_name(ctx, p)?
  let after_using = expression.expect_word(ctx, name.pos, "using")?
  let module = expression.parse_ident(ctx, after_using)?
  p = module.pos
  var args: List[Str] = []
  if expression.is_op(expression.peek(ctx, p), "(") {
    let open = expression.expect_op(ctx, p, "(")?
    p = open
    if expression.is_op(expression.peek(ctx, p), ")") {
      p = p + 1
    } else {
      var parens = 0
      var seg_start = -1
      var seg_end = -1
      var more = true
      while more {
        let tok = expression.peek(ctx, p)
        if tok.kind == token.Eof {
          return Err(expression.fail_at(tok))
        } else if expression.is_op(tok, "(") {
          parens = parens + 1
          if seg_start < 0 {
            seg_start = tok.start
          }
          seg_end = tok.end
          p = p + 1
        } else if expression.is_op(tok, ")") {
          if parens == 0 {
            if seg_start >= 0 {
              args += [ctx.text.byte_slice(offset: seg_start, length: seg_end - seg_start)]
            }
            p = p + 1
            more = false
          } else {
            parens = parens - 1
            if seg_start < 0 {
              seg_start = tok.start
            }
            seg_end = tok.end
            p = p + 1
          }
        } else if expression.is_op(tok, ",") and parens == 0 {
          if seg_start >= 0 {
            args += [ctx.text.byte_slice(offset: seg_start, length: seg_end - seg_start)]
          } else {
            args += [""]
          }
          seg_start = -1
          seg_end = -1
          p = p + 1
        } else {
          if seg_start < 0 {
            seg_start = tok.start
          }
          seg_end = tok.end
          p = p + 1
        }
      }
    }
  }
  let virtual = ast.CreateVirtual(name: name.value, if_not_exists: if_not_exists, module_name: module.value, args: args)
  Ok(expression.Step(pos: p, value: ast.MakeVirtual(virtual)))
}

pure parse_alter(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_alter = expression.expect_word(ctx, pos, "alter")?
  let after_table = expression.expect_word(ctx, after_alter, "table")?
  let table = expression.parse_table_name(ctx, after_table)?
  let action_tok = expression.peek(ctx, table.pos)
  if expression.is_word(action_tok, "rename") {
    let next = expression.peek(ctx, table.pos + 1)
    if expression.is_word(next, "to") {
      let new_name = expression.parse_ident(ctx, table.pos + 2)?
      let action = ast.RenameTable(new_name.value)
      let alter = ast.AlterTable(table: table.value, action: action)
      Ok(expression.Step(pos: new_name.pos, value: ast.Alter(alter)))
    } else {
      var q = table.pos + 1
      if expression.is_word(next, "column") {
        q = q + 1
      }
      let from = expression.parse_ident(ctx, q)?
      let after_to = expression.expect_word(ctx, from.pos, "to")?
      let to = expression.parse_ident(ctx, after_to)?
      let rename = ast.ColumnRename(from: from.value, to: to.value)
      let action = ast.RenameColumn(rename)
      let alter = ast.AlterTable(table: table.value, action: action)
      Ok(expression.Step(pos: to.pos, value: ast.Alter(alter)))
    }
  } else if expression.is_word(action_tok, "add") {
    var q = table.pos + 1
    if expression.is_word(expression.peek(ctx, q), "constraint") {
      let named = expression.parse_ident(ctx, q + 1)?
      let after_check = expression.expect_word(ctx, named.pos, "check")?
      let open = expression.expect_op(ctx, after_check, "(")?
      let cond = expression.parse_expr(ctx, open, depth)?
      let close = expression.expect_op(ctx, cond.pos, ")")?
      return Err(unsupported_after(ctx, close, "ADD CONSTRAINT"))
    }
    if expression.is_word(expression.peek(ctx, q), "column") {
      q = q + 1
    }
    let col = parse_column_def(ctx, q, depth + 1)?
    let action = ast.AddColumn(col.value)
    let alter = ast.AlterTable(table: table.value, action: action)
    Ok(expression.Step(pos: col.pos, value: ast.Alter(alter)))
  } else if expression.is_word(action_tok, "drop") {
    var q = table.pos + 1
    if expression.is_word(expression.peek(ctx, q), "constraint") {
      let named = expression.parse_ident(ctx, q + 1)?
      return Err(unsupported_after(ctx, named.pos, "DROP CONSTRAINT"))
    }
    if expression.is_word(expression.peek(ctx, q), "column") {
      q = q + 1
    }
    let col = expression.parse_ident(ctx, q)?
    let action = ast.DropColumn(col.value)
    let alter = ast.AlterTable(table: table.value, action: action)
    Ok(expression.Step(pos: col.pos, value: ast.Alter(alter)))
  } else if expression.is_word(action_tok, "alter") {
    var q = table.pos + 1
    if expression.is_word(expression.peek(ctx, q), "column") {
      q = q + 1
    }
    let col = expression.parse_ident(ctx, q)?
    var r = col.pos
    let mode = expression.peek(ctx, r)
    if expression.is_word(mode, "drop") {
      r = expression.expect_word(ctx, r + 1, "not")?
      r = expression.expect_word(ctx, r, "null")?
      Err(unsupported_after(ctx, r, "ALTER COLUMN DROP NOT NULL"))
    } else if expression.is_word(mode, "set") {
      r = expression.expect_word(ctx, r + 1, "not")?
      r = expression.expect_word(ctx, r, "null")?
      Err(unsupported_after(ctx, r, "ALTER COLUMN SET NOT NULL"))
    } else {
      Err(expression.fail_at(mode))
    }
  } else {
    Err(expression.fail_at(action_tok))
  }
}

pure parse_assignment(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Assignment], failure.DbError] {
  if expression.is_op(expression.peek(ctx, pos), "(") {
    let open = expression.expect_op(ctx, pos, "(")?
    let cols = parse_ident_list(ctx, open)?
    let close = expression.expect_op(ctx, cols.pos, ")")?
    let eq = expression.expect_op(ctx, close, "=")?
    let expr = expression.parse_expr(ctx, eq, depth)?
    Ok(expression.Step(pos: expr.pos, value: ast.Assignment(columns: cols.value, expr: expr.value)))
  } else {
    let name = expression.parse_ident(ctx, pos)?
    let eq = expression.expect_op(ctx, name.pos, "=")?
    let expr = expression.parse_expr(ctx, eq, depth)?
    Ok(expression.Step(pos: expr.pos, value: ast.Assignment(columns: [name.value], expr: expr.value)))
  }
}

pure parse_assignment_list(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[List[ast.Assignment]], failure.DbError] {
  let first = parse_assignment(ctx, pos, depth)?
  var items: List[ast.Assignment] = [first.value]
  var p = first.pos
  var more = true
  while more and expression.is_op(expression.peek(ctx, p), ",") {
    let item = parse_assignment(ctx, p + 1, depth)?
    items += [item.value]
    p = item.pos
  }
  Ok(expression.Step(pos: p, value: items))
}

pure parse_upsert(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Upsert], failure.DbError] {
  let after_on = expression.expect_word(ctx, pos, "on")?
  let after_conflict = expression.expect_word(ctx, after_on, "conflict")?
  var p = after_conflict
  var target: List[ast.IndexedColumn] = []
  var target_filter: ast.Expr? = null
  if expression.is_op(expression.peek(ctx, p), "(") {
    let open = expression.expect_op(ctx, p, "(")?
    let cols = parse_indexed_column_list(ctx, open, depth)?
    p = expression.expect_op(ctx, cols.pos, ")")?
    target = cols.value
    if expression.is_word(expression.peek(ctx, p), "where") {
      let cond = expression.parse_expr(ctx, p + 1, depth)?
      target_filter = cond.value
      p = cond.pos
    }
  }
  let after_do = expression.expect_word(ctx, p, "do")?
  let action = expression.peek(ctx, after_do)
  if expression.is_word(action, "nothing") {
    let upsert = ast.Upsert(target: target, target_filter: target_filter, assignments: null, filter: null)
    Ok(expression.Step(pos: after_do + 1, value: upsert))
  } else if expression.is_word(action, "update") {
    let after_set = expression.expect_word(ctx, after_do + 1, "set")?
    let assigns = parse_assignment_list(ctx, after_set, depth)?
    var q = assigns.pos
    var filter: ast.Expr? = null
    if expression.is_word(expression.peek(ctx, q), "where") {
      let cond = expression.parse_expr(ctx, q + 1, depth)?
      filter = cond.value
      q = cond.pos
    }
    let assign_opt: List[ast.Assignment]? = assigns.value
    let upsert = ast.Upsert(target: target, target_filter: target_filter, assignments: assign_opt, filter: filter)
    Ok(expression.Step(pos: q, value: upsert))
  } else {
    Err(expression.fail_at(action))
  }
}

pure parse_insert(ctx: expression.Ctx, pos: Int, depth: Int, with_clause: ast.WithClause?) -> Result[expression.Step[ast.Statement], failure.DbError] {
  var p = pos
  var conflict = ast.ConflictDefault
  if expression.is_word(expression.peek(ctx, p), "replace") {
    conflict = ast.ConflictReplace
    p = p + 1
  } else {
    p = expression.expect_word(ctx, p, "insert")?
    if expression.is_word(expression.peek(ctx, p), "or") {
      let tok = expression.peek(ctx, p + 1)
      if expression.is_word(tok, "rollback") {
        conflict = ast.ConflictRollback
      } else if expression.is_word(tok, "abort") {
        conflict = ast.ConflictAbort
      } else if expression.is_word(tok, "fail") {
        conflict = ast.ConflictFail
      } else if expression.is_word(tok, "ignore") {
        conflict = ast.ConflictIgnore
      } else if expression.is_word(tok, "replace") {
        conflict = ast.ConflictReplace
      } else {
        return Err(expression.fail_at(tok))
      }
      p = p + 2
    }
  }
  p = expression.expect_word(ctx, p, "into")?
  let table = expression.parse_table_name(ctx, p)?
  p = table.pos
  var alias: Str? = null
  if expression.is_word(expression.peek(ctx, p), "as") {
    let named = expression.parse_ident(ctx, p + 1)?
    alias = named.value
    p = named.pos
  }
  var columns: List[Str] = []
  if expression.is_op(expression.peek(ctx, p), "(") {
    let open = expression.expect_op(ctx, p, "(")?
    let listed = parse_ident_list(ctx, open)?
    columns = listed.value
    p = expression.expect_op(ctx, listed.pos, ")")?
  }
  var source: ast.InsertSource = ast.InsertDefaults
  if expression.is_word(expression.peek(ctx, p), "default") {
    p = expression.expect_word(ctx, p + 1, "values")?
  } else {
    let query = expression.parse_select(ctx, p, depth + 1, null)?
    source = ast.InsertSelect(query.value)
    p = query.pos
  }
  var upserts: List[ast.Upsert] = []
  var more_upserts = true
  var last_target_missing = false
  while more_upserts {
    let tok = expression.peek(ctx, p)
    if expression.is_word(tok, "on") and expression.is_word(expression.peek(ctx, p + 1), "conflict") {
      if last_target_missing {
        return Err(expression.fail_at(tok))
      }
      let upsert = parse_upsert(ctx, p, depth)?
      upserts += [upsert.value]
      last_target_missing = upsert.value.target.len() == 0
      p = upsert.pos
    } else {
      more_upserts = false
    }
  }
  var returning: List[ast.OutputColumn] = []
  if expression.is_word(expression.peek(ctx, p), "returning") {
    let listed = expression.parse_returning(ctx, p, depth + 1)?
    returning = listed.value
    p = listed.pos
  }
  let insert = ast.Insert(with_clause: with_clause, conflict: conflict, table: table.value, alias: alias, columns: columns, source: source, upserts: upserts, returning: returning)
  Ok(expression.Step(pos: p, value: ast.InsertRows(insert)))
}

pure parse_update(ctx: expression.Ctx, pos: Int, depth: Int, with_clause: ast.WithClause?) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_update = expression.expect_word(ctx, pos, "update")?
  var p = after_update
  var conflict = ast.ConflictDefault
  if expression.is_word(expression.peek(ctx, p), "or") {
    let tok = expression.peek(ctx, p + 1)
    if expression.is_word(tok, "rollback") {
      conflict = ast.ConflictRollback
    } else if expression.is_word(tok, "abort") {
      conflict = ast.ConflictAbort
    } else if expression.is_word(tok, "fail") {
      conflict = ast.ConflictFail
    } else if expression.is_word(tok, "ignore") {
      conflict = ast.ConflictIgnore
    } else if expression.is_word(tok, "replace") {
      conflict = ast.ConflictReplace
    } else {
      return Err(expression.fail_at(tok))
    }
    p = p + 2
  }
  let target = expression.parse_table_source(ctx, p, depth)?
  p = expression.expect_word(ctx, target.pos, "set")?
  let assigns = parse_assignment_list(ctx, p, depth)?
  p = assigns.pos
  var source: ast.Source? = null
  if expression.is_word(expression.peek(ctx, p), "from") {
    let src = expression.parse_source(ctx, p + 1, depth)?
    source = src.value
    p = src.pos
  }
  var filter: ast.Expr? = null
  if expression.is_word(expression.peek(ctx, p), "where") {
    let cond = expression.parse_expr(ctx, p + 1, depth)?
    filter = cond.value
    p = cond.pos
  }
  var returning: List[ast.OutputColumn] = []
  if expression.is_word(expression.peek(ctx, p), "returning") {
    let listed = expression.parse_returning(ctx, p, depth + 1)?
    returning = listed.value
    p = listed.pos
  }
  let update = ast.Update(with_clause: with_clause, conflict: conflict, target: target.value, assignments: assigns.value, source: source, filter: filter, returning: returning)
  Ok(expression.Step(pos: p, value: ast.UpdateRows(update)))
}

pure parse_delete(ctx: expression.Ctx, pos: Int, depth: Int, with_clause: ast.WithClause?) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_delete = expression.expect_word(ctx, pos, "delete")?
  let after_from = expression.expect_word(ctx, after_delete, "from")?
  let target = expression.parse_table_source(ctx, after_from, depth)?
  var p = target.pos
  var filter: ast.Expr? = null
  if expression.is_word(expression.peek(ctx, p), "where") {
    let cond = expression.parse_expr(ctx, p + 1, depth)?
    filter = cond.value
    p = cond.pos
  }
  var returning: List[ast.OutputColumn] = []
  if expression.is_word(expression.peek(ctx, p), "returning") {
    let listed = expression.parse_returning(ctx, p, depth + 1)?
    returning = listed.value
    p = listed.pos
  }
  let deletion = ast.Delete(with_clause: with_clause, target: target.value, filter: filter, returning: returning)
  Ok(expression.Step(pos: p, value: ast.DeleteRows(deletion)))
}

pure parse_create(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_create = expression.expect_word(ctx, pos, "create")?
  var p = after_create
  var temporary = false
  var unique = false
  let first = expression.peek(ctx, p)
  if expression.is_word(first, "temp") or expression.is_word(first, "temporary") {
    temporary = true
    p = p + 1
  } else if expression.is_word(first, "unique") {
    unique = true
    p = p + 1
  }
  let head = expression.peek(ctx, p)
  if unique and !expression.is_word(head, "index") {
    Err(expression.fail_at(head))
  } else if temporary and expression.is_word(head, "index") {
    Err(expression.fail_at(head))
  } else if expression.is_word(head, "table") {
    parse_create_table(ctx, p, depth, temporary)
  } else if expression.is_word(head, "index") {
    parse_create_index(ctx, p, depth, unique)
  } else if expression.is_word(head, "view") {
    parse_create_view(ctx, p, depth, temporary)
  } else if expression.is_word(head, "trigger") {
    parse_create_trigger(ctx, p, depth, temporary)
  } else if expression.is_word(head, "virtual") {
    parse_create_virtual(ctx, p, depth)
  } else {
    Err(expression.fail_at(head))
  }
}

pure parse_statement(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let tok = expression.peek(ctx, pos)
  if tok.kind == token.Eof {
    return Err(expression.fail_at(tok))
  } else if tok.kind == token.Illegal {
    return Err(expression.fail_at(tok))
  } else if tok.kind != token.Word {
    return Err(expression.fail_at(tok))
  }
  let word = token.fold(tok.text)
  if word == "select" or word == "values" {
    let query = expression.parse_select(ctx, pos, depth, null)?
    Ok(expression.Step(pos: query.pos, value: ast.Query(query.value)))
  } else if word == "with" {
    let with_clause = expression.parse_with_clause(ctx, pos, depth)?
    let after = expression.peek(ctx, with_clause.pos)
    if expression.is_word(after, "select") or expression.is_word(after, "values") {
      let query = expression.parse_select(ctx, with_clause.pos, depth, with_clause.value)?
      Ok(expression.Step(pos: query.pos, value: ast.Query(query.value)))
    } else if expression.is_word(after, "insert") or expression.is_word(after, "replace") {
      parse_insert(ctx, with_clause.pos, depth, with_clause.value)
    } else if expression.is_word(after, "update") {
      parse_update(ctx, with_clause.pos, depth, with_clause.value)
    } else if expression.is_word(after, "delete") {
      parse_delete(ctx, with_clause.pos, depth, with_clause.value)
    } else {
      Err(expression.fail_at(after))
    }
  } else if word == "insert" or word == "replace" {
    parse_insert(ctx, pos, depth, null)
  } else if word == "update" {
    parse_update(ctx, pos, depth, null)
  } else if word == "delete" {
    parse_delete(ctx, pos, depth, null)
  } else if word == "create" {
    parse_create(ctx, pos, depth)
  } else if word == "drop" {
    parse_drop(ctx, pos, depth)
  } else if word == "alter" {
    parse_alter(ctx, pos, depth)
  } else if word == "begin" {
    parse_begin(ctx, pos, depth)
  } else if word == "commit" or word == "end" {
    parse_commit(ctx, pos, depth)
  } else if word == "rollback" {
    parse_rollback(ctx, pos, depth)
  } else if word == "savepoint" {
    let after = expression.expect_word(ctx, pos, "savepoint")?
    let name = expression.parse_ident(ctx, after)?
    Ok(expression.Step(pos: name.pos, value: ast.Savepoint(name.value)))
  } else if word == "release" {
    let after = expression.expect_word(ctx, pos, "release")?
    var q = after
    if expression.is_word(expression.peek(ctx, q), "savepoint") {
      q = q + 1
    }
    let name = expression.parse_ident(ctx, q)?
    Ok(expression.Step(pos: name.pos, value: ast.Release(name.value)))
  } else if word == "pragma" {
    parse_pragma(ctx, pos, depth)
  } else if word == "explain" {
    parse_explain(ctx, pos, depth)
  } else if word == "attach" {
    parse_attach(ctx, pos, depth)
  } else if word == "detach" {
    parse_detach(ctx, pos, depth)
  } else if word == "vacuum" {
    parse_vacuum(ctx, pos, depth)
  } else if word == "analyze" {
    parse_analyze(ctx, pos, depth)
  } else if word == "reindex" {
    parse_reindex(ctx, pos, depth)
  } else {
    Err(expression.fail_at(tok))
  }
}

pure parse_pragma_value(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Expr], failure.DbError] {
  let tok = expression.peek(ctx, pos)
  match tok.kind {
    token.StringLit(decoded) => {
      let bytes_val = bytes.from_text(decoded)
      if bytes_val.len() > ctx.limits.value_bytes {
        Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: "string or blob too big"))
      } else {
        Ok(expression.Step(pos: pos + 1, value: ast.Literal(value.SqlText(bytes_val))))
      }
    },
    token.Quoted(style, decoded) => {
      let ref = ast.ColumnRef(schema: null, table: null, name: decoded, double_quoted: style == token.Double)
      Ok(expression.Step(pos: pos + 1, value: ast.Column(ref)))
    },
    token.IntLit(v) => Ok(expression.Step(pos: pos + 1, value: ast.Literal(value.SqlInt(v)))),
    token.RealLit(f) => Ok(expression.Step(pos: pos + 1, value: ast.Literal(value.SqlReal(f)))),
    token.HexBig => Err(failure.DbError.Sql(message: "hex literal too big: " + tok.text)),
    token.Op => if tok.text == "+" or tok.text == "-" {
      let num = expression.peek(ctx, pos + 1)
      match num.kind {
        token.IntLit(v) => {
          let inner = ast.Literal(value.SqlInt(v))
          let signed = if tok.text == "-" { ast.Unary(ast.Negate, inner) } else { ast.Unary(ast.Identity, inner) }
          Ok(expression.Step(pos: pos + 2, value: signed))
        },
        token.RealLit(f) => {
          let inner = ast.Literal(value.SqlReal(f))
          let signed = if tok.text == "-" { ast.Unary(ast.Negate, inner) } else { ast.Unary(ast.Identity, inner) }
          Ok(expression.Step(pos: pos + 2, value: signed))
        },
        token.HexBig => Err(failure.DbError.Sql(message: "hex literal too big: " + num.text)),
        else => Err(expression.fail_at(num))
      }
    } else {
      Err(expression.fail_at(tok))
    },
    token.Word => {
      let word = token.fold(tok.text)
      let allowed = ident_word(tok) != null or word == "on" or word == "delete" or word == "default"
      if !allowed {
        return Err(expression.fail_at(tok))
      }
      let ref = ast.ColumnRef(schema: null, table: null, name: tok.text, double_quoted: false)
      Ok(expression.Step(pos: pos + 1, value: ast.Column(ref)))
    },
    else => Err(expression.fail_at(tok))
  }
}

pure parse_pragma(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let p0 = expression.expect_word(ctx, pos, "pragma")?
  let first = expression.parse_ident(ctx, p0)?
  var schema: Str? = null
  var name = first.value
  var p = first.pos
  if expression.is_op(expression.peek(ctx, p), ".") {
    let second = expression.parse_ident(ctx, p + 1)?
    schema = first.value
    name = second.value
    p = second.pos
  }
  var argument: ast.Expr? = null
  if expression.is_op(expression.peek(ctx, p), "=") {
    let with_eq = expression.expect_op(ctx, p, "=")?
    let value = parse_pragma_value(ctx, with_eq, depth)?
    argument = value.value
    p = value.pos
  } else if expression.is_op(expression.peek(ctx, p), "(") {
    let open = expression.expect_op(ctx, p, "(")?
    let value = parse_pragma_value(ctx, open, depth)?
    p = expression.expect_op(ctx, value.pos, ")")?
    argument = value.value
  }
  let pragma = ast.Pragma(schema: schema, name: name, argument: argument)
  Ok(expression.Step(pos: p, value: ast.RunPragma(pragma)))
}

pure parse_drop(ctx: expression.Ctx, pos: Int, depth: Int) -> Result[expression.Step[ast.Statement], failure.DbError] {
  let after_drop = expression.expect_word(ctx, pos, "drop")?
  let kind_tok = expression.peek(ctx, after_drop)
  var kind = ast.TableObject
  if expression.is_word(kind_tok, "table") {
    kind = ast.TableObject
  } else if expression.is_word(kind_tok, "index") {
    kind = ast.IndexObject
  } else if expression.is_word(kind_tok, "view") {
    kind = ast.ViewObject
  } else if expression.is_word(kind_tok, "trigger") {
    kind = ast.TriggerObject
  } else {
    return Err(expression.fail_at(kind_tok))
  }
  var p = after_drop + 1
  var if_exists = false
  if expression.is_word(expression.peek(ctx, p), "if") {
    let after_if = expression.expect_word(ctx, p + 1, "exists")?
    if_exists = true
    p = after_if
  }
  let name = expression.parse_table_name(ctx, p)?
  let obj = ast.DropObject(kind: kind, name: name.value, if_exists: if_exists)
  Ok(expression.Step(pos: name.pos, value: ast.Drop(obj)))
}
