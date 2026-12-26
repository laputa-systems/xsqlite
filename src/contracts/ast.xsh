##! Parsed SQL. Identifiers keep their source spelling; comparison folds ASCII case.

use src.contracts.value

## A column reference. A double-quoted name that resolves to no column is a string literal in SQLite, so quoting is kept.
export type ColumnRef = {schema: Str?, table: Str?, name: Str, double_quoted: Bool}

## Prefix and postfix operators.
export enum UnaryOp { Negate, Identity, BitNot, LogicalNot, IsNullTest, NotNullTest }

## Infix operators.
export enum BinaryOp { Concat, Multiply, Divide, Remainder, Add, Subtract, BitAnd, BitOr, ShiftLeft, ShiftRight, Less, LessEqual, Greater, GreaterEqual, Equal, NotEqual, Is, IsNot, LogicalAnd, LogicalOr, JsonExtract, JsonExtractText }

## Pattern operators.
export enum PatternOp { Like, Glob, Regexp, Match }

## A pattern test.
export type PatternTest = {op: PatternOp, negated: Bool, subject: Expr, pattern: Expr, escape: Expr?}

## A range test.
export type RangeTest = {negated: Bool, subject: Expr, low: Expr, high: Expr}

## The right side of IN.
export enum InSource { InList(List[Expr]), InSelect(Select), InTable(TableName) }

## A membership test.
export type InTest = {negated: Bool, subject: Expr, source: InSource}

## One WHEN arm.
export type CaseArm = {condition: Expr, result: Expr}

## A CASE expression.
export type CaseExpr = {subject: Expr?, arms: List[CaseArm], otherwise: Expr?}

## A scalar, aggregate or window function call.
export type FunctionCall = {name: Str, distinct: Bool, star: Bool, args: List[Expr], order_by: List[OrderTerm], filter: Expr?, over: WindowRef?}

## The action of RAISE.
export enum RaiseAction { RaiseIgnore, RaiseRollback, RaiseAbort, RaiseFail }

## An expression. Parameters carry their one-based binding index. Boolean is the bare word TRUE or FALSE, never a column: IS and IS NOT test truth against it, and elsewhere it is 1 or 0.
export enum Expr {
  Literal(value.Value), Boolean(Bool), Parameter(Int), Column(ColumnRef), Unary(UnaryOp, Expr), Binary(BinaryOp, Expr, Expr),
  Pattern(PatternTest), Between(RangeTest), In(InTest), Collate(Expr, Str), Cast(Expr, Str), Case(CaseExpr),
  Function(FunctionCall), Exists(Select), Scalar(Select), RowValue(List[Expr]), Raise(RaiseAction, Expr?)
}

## Sort direction and NULL placement. nulls_first is null when the source leaves the default.
export type OrderTerm = {expr: Expr, descending: Bool, nulls_first: Bool?}

## Window frame units.
export enum FrameUnit { Rows, Range, Groups }

## A window frame boundary.
export enum FrameBound { UnboundedPreceding, Preceding(Expr), CurrentRow, Following(Expr), UnboundedFollowing }

## Rows removed from a window frame.
export enum FrameExclude { ExcludeNoOthers, ExcludeCurrentRow, ExcludeGroup, ExcludeTies }

## A window frame.
export type Frame = {unit: FrameUnit, start: FrameBound, end: FrameBound, exclude: FrameExclude}

## A window definition.
export type WindowSpec = {base: Str?, partition_by: List[Expr], order_by: List[OrderTerm], frame: Frame?}

## The target of OVER.
export enum WindowRef { WindowName(Str), WindowInline(WindowSpec) }

## An entry of the WINDOW clause.
export type NamedWindow = {name: Str, spec: WindowSpec}

## A schema-qualified name.
export type TableName = {schema: Str?, name: Str}

## An index hint.
export enum IndexHint { AnyIndex, IndexedBy(Str), NotIndexed }

## A table in FROM.
export type TableSource = {table: TableName, alias: Str?, hint: IndexHint}

## A subquery in FROM.
export type SelectSource = {select: Select, alias: Str?}

## A table-valued function in FROM.
export type FunctionSource = {name: TableName, args: List[Expr], alias: Str?}

## Join operators.
export enum JoinKind { InnerJoin, CrossJoin, LeftJoin, RightJoin, FullJoin }

## A join. alias is the alias of a parenthesized join.
export type JoinSource = {kind: JoinKind, natural: Bool, left: Source, right: Source, on: Expr?, using_columns: List[Str], alias: Str?}

## A row source in FROM.
export enum Source { FromTable(TableSource), FromSelect(SelectSource), FromFunction(FunctionSource), FromJoin(JoinSource) }

## An output expression. source_text names the column when no alias is given.
export type OutputExpr = {expr: Expr, alias: Str?, source_text: Str}

## An entry of the select list or RETURNING.
export enum OutputColumn { AllColumns, TableColumns(Str), Output(OutputExpr) }

## One SELECT core.
export type SelectCore = {distinct: Bool, columns: List[OutputColumn], source: Source?, filter: Expr?, group_by: List[Expr], having: Expr?, windows: List[NamedWindow]}

## Compound operators.
export enum CompoundOp { UnionDistinct, UnionAll, Intersect, Except }

## A select body.
export enum SelectBody { Core(SelectCore), Values(List[List[Expr]]), Compound(CompoundOp, SelectBody, SelectBody) }

## Materialization hint of a common table expression.
export enum Materialize { MaterializeDefault, Materialized, NotMaterialized }

## The query of a common table expression. The enum lets Select contain itself, which XSH records cannot.
export enum CteBody { CteSelect(Select) }

## A common table expression.
export type Cte = {name: Str, columns: List[Str], materialize: Materialize, body: CteBody}

## The WITH clause.
export type WithClause = {recursive: Bool, tables: List[Cte]}

## A complete query.
export type Select = {with_clause: WithClause?, body: SelectBody, order_by: List[OrderTerm], limit: Expr?, offset: Expr?}

## Conflict resolution.
export enum Conflict { ConflictDefault, ConflictRollback, ConflictAbort, ConflictFail, ConflictIgnore, ConflictReplace }

## An assignment. More than one column takes a row value.
export type Assignment = {columns: List[Str], expr: Expr}

## An indexed column or expression.
export type IndexedColumn = {expr: Expr, collation: Str?, descending: Bool}

## An UPSERT clause. A null assignments list is DO NOTHING.
export type Upsert = {target: List[IndexedColumn], target_filter: Expr?, assignments: List[Assignment]?, filter: Expr?}

## The rows of an INSERT.
export enum InsertSource { InsertSelect(Select), InsertDefaults }

## INSERT.
export type Insert = {with_clause: WithClause?, conflict: Conflict, table: TableName, alias: Str?, columns: List[Str], source: InsertSource, upserts: List[Upsert], returning: List[OutputColumn]}

## UPDATE.
export type Update = {with_clause: WithClause?, conflict: Conflict, target: TableSource, assignments: List[Assignment], source: Source?, filter: Expr?, returning: List[OutputColumn]}

## DELETE.
export type Delete = {with_clause: WithClause?, target: TableSource, filter: Expr?, returning: List[OutputColumn]}

## A foreign key action.
export enum ForeignAction { NoAction, Restrict, SetNull, SetDefault, Cascade }

## A REFERENCES clause.
export type ForeignKey = {columns: List[Str], table: Str, parent_columns: List[Str], on_delete: ForeignAction, on_update: ForeignAction, deferred: Bool}

## A generated column.
export type Generated = {expr: Expr, stored: Bool}

## A column definition. A null declared_type means none was written.
export type ColumnDef = {name: Str, declared_type: Str?, primary_key: Bool, primary_key_descending: Bool, primary_key_conflict: Conflict, autoincrement: Bool, not_null: Bool, not_null_conflict: Conflict, unique: Bool, unique_conflict: Conflict, default_value: Expr?, default_text: Str?, collation: Str?, checks: List[CheckRule], references: ForeignKey?, generated: Generated?}

## A PRIMARY KEY or UNIQUE table constraint.
export type KeyConstraint = {name: Str?, primary: Bool, columns: List[IndexedColumn], conflict: Conflict}

## A CHECK constraint. source_text is the text between its parentheses; a violation reports the name, or the source text when there is none.
export type CheckRule = {name: Str?, expr: Expr, source_text: Str}

## CREATE TABLE with a column list.
export type TableBody = {columns: List[ColumnDef], keys: List[KeyConstraint], checks: List[CheckRule], foreign_keys: List[ForeignKey], strict: Bool, without_rowid: Bool}

## What a new table is made from.
export enum TableDefinition { DefineColumns(TableBody), DefineSelect(Select) }

## CREATE TABLE.
export type CreateTable = {name: TableName, temporary: Bool, if_not_exists: Bool, definition: TableDefinition}

## CREATE INDEX.
export type CreateIndex = {name: TableName, unique: Bool, if_not_exists: Bool, table: Str, columns: List[IndexedColumn], filter: Expr?}

## CREATE VIEW.
export type CreateView = {name: TableName, temporary: Bool, if_not_exists: Bool, columns: List[Str], select: Select}

## When a trigger runs.
export enum TriggerTime { Before, After, InsteadOf }

## The change that fires a trigger.
export enum TriggerEvent { OnInsert, OnDelete, OnUpdate(List[Str]) }

## CREATE TRIGGER.
export type CreateTrigger = {name: TableName, temporary: Bool, if_not_exists: Bool, time: TriggerTime, event: TriggerEvent, table: TableName, condition: Expr?, body: List[Statement]}

## CREATE VIRTUAL TABLE. Arguments keep their source text.
export type CreateVirtual = {name: TableName, if_not_exists: Bool, module_name: Str, args: List[Str]}

## Kinds of schema object.
export enum ObjectKind { TableObject, IndexObject, ViewObject, TriggerObject }

## DROP.
export type DropObject = {kind: ObjectKind, name: TableName, if_exists: Bool}

## A column rename.
export type ColumnRename = {from: Str, to: Str}

## ALTER TABLE actions.
export enum AlterAction { RenameTable(Str), RenameColumn(ColumnRename), AddColumn(ColumnDef), DropColumn(Str) }

## ALTER TABLE.
export type AlterTable = {table: TableName, action: AlterAction}

## Transaction modes.
export enum BeginMode { BeginDeferred, BeginImmediate, BeginExclusive }

## PRAGMA. argument is null when the pragma is only read.
export type Pragma = {schema: Str?, name: Str, argument: Expr?}

## VACUUM. schema is the optional database name and into the output file of VACUUM INTO.
export type Vacuum = {schema: Str?, into: Expr?}

## ATTACH DATABASE file AS name. file is the path expression and name the schema name.
export type AttachDatabase = {file: Expr, name: Str}

## ANALYZE. schema is the optional database qualifier and name is null for a whole database or the table or index to analyze. A bare name that matches a database analyzes that database.
export type AnalyzeTarget = {schema: Str?, name: Str?}

## REINDEX. schema is the optional database qualifier and name is null to rebuild every database; otherwise name is a table, index, collation or EXPRESSIONS.
export type ReindexTarget = {schema: Str?, name: Str?}

## One SQL statement.
export enum Statement {
  Query(Select), InsertRows(Insert), UpdateRows(Update), DeleteRows(Delete), MakeTable(CreateTable), MakeIndex(CreateIndex),
  MakeView(CreateView), MakeTrigger(CreateTrigger), MakeVirtual(CreateVirtual), Drop(DropObject), Alter(AlterTable),
  Begin(BeginMode), Commit, RollbackAll, RollbackTo(Str), Savepoint(Str), Release(Str), RunPragma(Pragma), RunVacuum(Vacuum),
  Attach(AttachDatabase), Detach(Str), Analyze(AnalyzeTarget), Reindex(ReindexTarget)
}

## A parsed statement with its source text and parameters. parameter_names is indexed by binding index minus one; null marks an anonymous parameter.
export type Parsed = {statement: Statement, text: Str, parameter_names: List[Str?], tail: Str}
