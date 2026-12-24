##! Resolved schema objects shared by the catalog and the executor.

use src.contracts.ast
use src.contracts.value

## A resolved column.
export type Column = {definition: ast.ColumnDef, affinity: value.Affinity, collation: value.Collation, hidden: Bool}

## A key part of an index. column is null for an expression key.
export type IndexKey = {column: Int?, expr: ast.Expr, collation: value.Collation, descending: Bool}

## A resolved index. automatic marks an index that enforces a constraint and has no SQL text.
export type Index = {name: Str, table: Str, root_page: Int, unique: Bool, automatic: Bool, keys: List[IndexKey], filter: ast.Expr?, sql: Str?}

## A resolved table. rowid_alias is the position of an INTEGER PRIMARY KEY column.
export type Table = {name: Str, root_page: Int, columns: List[Column], body: ast.TableBody, rowid_alias: Int?, indexes: List[Index], sql: Str}

## A view.
export type View = {name: Str, definition: ast.CreateView, sql: Str}

## A trigger.
export type Trigger = {name: Str, definition: ast.CreateTrigger, sql: Str}

## The schema of one database, keyed by ASCII-lowercase object name. cookie is the header's schema cookie.
export type Schema = {cookie: Int, tables: Map[Table], views: Map[View], triggers: Map[Trigger]}

## A stored row with its rowid; a WITHOUT ROWID row has none.
export type Row = {rowid: Int?, values: List[value.Value]}
