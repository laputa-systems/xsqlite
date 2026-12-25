##! Physical resources of one open database file, kept apart from logical snapshots and connections.

## The opened descriptors of one database file: database holds the opened database descriptor and wal_index its opened shared-memory descriptor. Nothing reopens either by path. The scope that opened them owns them; procedures borrow them as arguments. A copy aliases the same descriptors and grants nothing new. Lock state is asked of the descriptor, never remembered in a value.
export type Session = {path: Path, database: FsFile, wal_index: FsFile?}
