##! Relational execution shared by expression evaluation, functions, operators and statements.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value

## A column an expression can name. source is the table alias, or the table name when there is none. rowid marks the implicit rowid, which any of its three names reaches and * leaves out.
export type ScopeColumn = {source: Str?, name: Str, affinity: value.Affinity, collation: value.Collation, hidden: Bool, rowid: Bool}

## The columns of one query level, in the order of its row values.
export type Scope = {columns: List[ScopeColumn]}

## Connection facts a function may read. now_ms is fixed when the statement starts, so every call in one statement sees the same time.
export type Facts = {last_rowid: Int, changes: Int, total_changes: Int, now_ms: Int}

## Everything an expression reads. scopes[0] and rows[0] are the innermost query level; the levels after it enclose it. The two lists have equal length.
export type Env = {scopes: List[Scope], rows: List[List[value.Value]], parameters: List[value.Value], facts: Facts, limits: transaction.Limits}

## An evaluated operand. collation is null when the operand has none; explicit marks one written with COLLATE, which wins over a column's; json marks SQLite's JSON subtype, which JSON functions produce and inspect instead of quoting the text again.
export type Operand = {value: value.Value, affinity: value.Affinity, collation: value.Collation?, explicit: Bool, json: Bool}

## Runs a nested SELECT for an expression and returns at most row_limit rows. The query module supplies it, so expression evaluation does not import the query module.
export type QueryRunner = proc(select: ast.Select, outer: Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError]

## Calls a scalar function by its lowercase name. The result is null when no function has that name; a known name with a wrong argument count fails with Sql. The returned operand carries the function's JSON subtype.
export type FunctionCaller = proc(name: Str, args: List[Operand], facts: Facts) -> Result[Operand?, failure.DbError]
