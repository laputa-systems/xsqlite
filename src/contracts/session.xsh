##! Physical resources of one open database file, kept apart from logical snapshots and connections.

## The live lock handles of one open file. The scope that opened them owns them; procedures borrow them as arguments.
## A copy aliases the same handles and grants nothing new. Lock state is asked of the handle, never remembered in a value.
export type Session = {path: Path, database: FsLock, wal_index: FsLock?}
