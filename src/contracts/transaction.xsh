##! Transaction, locking and journal states shared by the pager and the connection.

## Rollback-journal lock levels in increasing strength.
export enum LockLevel { Unlocked, Shared, Reserved, Pending, Exclusive }

## Journal modes the engine can recognize.
export enum JournalMode { DeleteJournal, TruncateJournal, PersistJournal, MemoryJournal, WalJournal, NoJournal }

## Synchronous levels.
export enum SyncLevel { SyncOff, SyncNormal, SyncFull, SyncExtra }

## Connection transaction state.
export enum TransactionState { AutoCommit, ReadTransaction, WriteTransaction }

## Bounds that apply to one connection. A breach fails with ResourceLimit or TooBig.
export type Limits = {value_bytes: Int, sql_bytes: Int, expression_depth: Int, compound_terms: Int, columns: Int, parameters: Int, trigger_depth: Int, dirty_pages: Int, sort_rows: Int}
