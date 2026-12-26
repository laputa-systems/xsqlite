##! Logical connection state and the row cursor shared by the API, executor and CLI.

use src.contracts.page
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value

## How a database is opened.
export enum OpenMode { OpenReadOnly, OpenReadWrite, OpenCreate }

## The durability profile a connection is opened with. Durable keeps atomic rollback-journal or WAL commits and crash-consistent recovery; UnsafeNonDurable is an explicit opt-in required before PRAGMA journal_mode = OFF or PRAGMA synchronous = OFF is accepted on a file connection.
export enum DurabilityProfile { Durable, UnsafeNonDurable }

## Whether an open asks to load SQLite extensions. Loadable extensions are excluded from xsqlite: ExtensionDisabled is the default and matches node:sqlite's allowExtension:false, and ExtensionEnabled fails closed with SQLite's not authorized refusal before any file or database is created.
export enum ExtensionLoading { ExtensionDisabled, ExtensionEnabled }

## The text a durability profile is reported as in CLI receipts and qualification records.
export pure durability_text(profile: DurabilityProfile) -> Str {
  match profile {
    Durable => "durable",
    UnsafeNonDurable => "unsafe",
  }
}

## An attached database: its name as written, its attach sequence number and its own snapshot and schema.
export type AttachedDatabase = {seq: Int, name: Str, snapshot: page.Snapshot, schema: schema.Schema}

## A savepoint and the state it restores, including the attached databases. base marks the frame an explicit BEGIN created, which no name addresses.
export type SavepointFrame = {name: Str, base: Bool, snapshot: page.Snapshot, schema: schema.Schema, attached: List[AttachedDatabase]}

## Logical state of one connection between statements. It holds no lock or descriptor; those belong to session.Session, which procedures take separately.
## An operation that changes state returns the next value; the caller drops the old one.
export type Connection = {mode: OpenMode, snapshot: page.Snapshot, schema: schema.Schema, state: transaction.TransactionState, journal: transaction.JournalMode, sync: transaction.SyncLevel, limits: transaction.Limits, foreign_keys: Bool, savepoints: List[SavepointFrame], last_rowid: Int, changes: Int, total_changes: Int, pragmas: Str, attached: List[AttachedDatabase]}

## The rows of one statement, produced as they are pulled. columns is empty when the statement returns no rows.
## The stream reads one snapshot and is unaffected by later changes. Ending or dropping it releases the read lock it holds.
export type Cursor = {columns: List[Str], rows: Stream[List[value.Value]]}

## A started statement. A statement that writes finishes its changes before it returns, so connection is final and cursor only yields RETURNING rows.
export type Execution = {connection: Connection, cursor: Cursor}
