##! Engine failures and their SQLite result codes.

## The constraint that rejected a change.
export enum ConstraintKind { CheckConstraint, ForeignKeyConstraint, NotNullConstraint, PrimaryKeyConstraint, TriggerConstraint, UniqueConstraint, RowidConstraint, DatatypeConstraint }

## Every failure the engine reports. Unsupported is raised before any persistent change.
export error DbError =
  Sql(message: Str) |
  Unsupported(feature: Str, message: Str) |
  Constraint(kind: ConstraintKind, message: Str) |
  Mismatch(message: Str) |
  TooBig(message: Str) |
  Range(message: Str) |
  Misuse(message: Str) |
  Busy(message: Str) |
  BusyRecovery(message: Str) |
  BusySnapshot(message: Str) |
  Locked(message: Str) |
  ReadOnly(message: Str) |
  Interrupted(message: Str) |
  SchemaChanged(message: Str) |
  CantOpen(message: Str) |
  NotADatabase(message: Str) |
  Corrupt(page: Int, message: Str) |
  Full(message: Str) |
  Io(operation: Str, message: Str) |
  ResourceLimit(limit: Str, message: Str)

## SQLite primary and extended result codes.
export type ResultCode = {primary: Int, extended: Int}

pure same(code: Int) -> ResultCode {
  ResultCode(primary: code, extended: code)
}

pure constraint_code(kind: ConstraintKind) -> Int {
  match kind {
    CheckConstraint => 275
    ForeignKeyConstraint => 787
    NotNullConstraint => 1299
    PrimaryKeyConstraint => 1555
    TriggerConstraint => 1811
    UniqueConstraint => 2067
    RowidConstraint => 2579
    DatatypeConstraint => 3091
  }
}

## Maps a failure to the codes SQLite reports for it. Unsupported features report the generic SQLITE_ERROR.
export pure result_code(failure: DbError) -> ResultCode {
  match failure {
    DbError.Sql {..} => same(1)
    DbError.Unsupported {..} => same(1)
    DbError.Constraint {kind, ..} => ResultCode(primary: 19, extended: constraint_code(kind))
    DbError.Mismatch {..} => same(20)
    DbError.TooBig {..} => same(18)
    DbError.Range {..} => same(25)
    DbError.Misuse {..} => same(21)
    DbError.Busy {..} => same(5)
    DbError.BusyRecovery {..} => ResultCode(primary: 5, extended: 261)
    DbError.BusySnapshot {..} => ResultCode(primary: 5, extended: 517)
    DbError.Locked {..} => same(6)
    DbError.ReadOnly {..} => same(8)
    DbError.Interrupted {..} => same(9)
    DbError.SchemaChanged {..} => same(17)
    DbError.CantOpen {..} => same(14)
    DbError.NotADatabase {..} => same(26)
    DbError.Corrupt {..} => same(11)
    DbError.Full {..} => same(13)
    DbError.Io {..} => same(10)
    DbError.ResourceLimit {..} => same(7)
  }
}
