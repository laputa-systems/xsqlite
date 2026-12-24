##! Connection state and statement results shared by the API, executor and CLI.

use src.contracts.page
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value

## How a database is opened.
export enum OpenMode { OpenReadOnly, OpenReadWrite, OpenCreate }

## A named savepoint and the state it restores.
export type SavepointFrame = {name: Str, snapshot: page.Snapshot, schema: schema.Schema}

## One connection between statements. An operation that changes state returns the next value; the caller drops the old one.
export type Connection = {mode: OpenMode, snapshot: page.Snapshot, schema: schema.Schema, state: transaction.TransactionState, lock: transaction.LockLevel, journal: transaction.JournalMode, sync: transaction.SyncLevel, limits: transaction.Limits, foreign_keys: Bool, savepoints: List[SavepointFrame], last_rowid: Int, changes: Int, total_changes: Int}

## The outcome of one statement. columns is empty when the statement returns no rows.
export type StatementResult = {connection: Connection, columns: List[Str], rows: List[List[value.Value]]}
