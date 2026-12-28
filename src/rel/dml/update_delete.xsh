##! DELETE over a snapshot, delegating to the conflict module so target and INSTEAD OF triggers, conflict handling and foreign key actions and checks run in one place.

use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.value
use src.rel.dml.conflict as dml_conflict

## Applies one parsed DELETE statement to a connection and returns the next connection with its RETURNING cursor. A failed statement returns DmlFailure carrying the connection that SQLite leaves behind.
export proc run_delete(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value]) -> Result[conn.Execution, dml_conflict.DmlFailure] {
  dml_conflict.run_delete(connection, deletion, parameters)
}
