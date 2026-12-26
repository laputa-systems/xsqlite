##! Prepared-statement cache over the native engine: stores parsed statements keyed by their SQL text up to a fixed capacity, counts hits, misses, compilations, evictions and invalidations, and clears the cache whenever the schema cookie changes so a schema change forces recompilation.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser

## A bounded prepared-statement cache. schema_cookie is the cookie the entries were compiled against; hits, misses, compilations, invalidations and evictions are cumulative counters.
export type Cache = {entries: Map[ast.Parsed], order: List[Str], capacity: Int, schema_cookie: Int?, hits: Int, misses: Int, compilations: Int, invalidations: Int, evictions: Int}

## One cache lookup: the next cache state, the prepared statement and whether it was a hit.
export type Preparation = {cache: Cache, prepared: ast.Parsed, hit: Bool}

## One cached statement execution: the next cache state and the engine execution.
export type CachedExecution = {cache: Cache, execution: conn.Execution}

## Creates an empty cache holding at most capacity statements, with a minimum capacity of one.
export pure empty(capacity: Int = 64) -> Cache {
  let size = if capacity < 1 { 1 } else { capacity }
  Cache(entries: {}, order: [], capacity: size, schema_cookie: null, hits: 0, misses: 0, compilations: 0, invalidations: 0, evictions: 0)
}

proc parse_single(sql: Str, limits: transaction.Limits) -> Result[ast.Parsed, failure.DbError] {
  let maybe = parser.parse_next(sql, limits)?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "incomplete input"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match parser.parse_next(parsed.tail, limits) {
    Ok(rest) => {
      if rest != null {
        return Err(failure.DbError.Sql(message: "only one statement at a time"))
      }
    },
    Err(error) => { return Err(error) },
  }
  Ok(parsed)
}

## Prepares sql against schema_cookie, reusing a cached parsed statement when the cookie is unchanged and the SQL text matches. A cookie change clears the cache and increments invalidations before compiling.
export proc prepare_cached(cache: Cache, sql: Str, schema_cookie: Int, limits: transaction.Limits) -> Result[Preparation, failure.DbError] {
  var entries = cache.entries
  var order = cache.order
  var invalidations = cache.invalidations
  if cache.schema_cookie != null {
    if (cache.schema_cookie ?? 0) != schema_cookie {
      entries = {}
      order = []
      invalidations += 1
    }
  }
  match entries.get(sql) {
    Ok(found) => {
      let next = Cache(entries: entries, order: order, capacity: cache.capacity, schema_cookie: schema_cookie, hits: cache.hits + 1, misses: cache.misses, compilations: cache.compilations, invalidations: invalidations, evictions: cache.evictions)
      Ok(Preparation(cache: next, prepared: found, hit: true))
    },
    Err(_) => {
      let parsed = parse_single(sql, limits)?
      var evictions = cache.evictions
      if entries.len() >= cache.capacity {
        let oldest = order[0]
        entries = entries.remove(oldest)
        order = order[1..]
        evictions += 1
      }
      entries[sql] = parsed
      order += [sql]
      let stored_cookie: Int? = schema_cookie
      let next = Cache(entries: entries, order: order, capacity: cache.capacity, schema_cookie: stored_cookie, hits: cache.hits, misses: cache.misses + 1, compilations: cache.compilations + 1, invalidations: invalidations, evictions: evictions)
      Ok(Preparation(cache: next, prepared: parsed, hit: false))
    },
  }
}

## Prepares sql through the cache and runs it on connection with parameters. The schema cookie supplied to the cache is connection.schema.cookie, so a schema-changing statement invalidates the next call.
export proc execute_cached(cache: Cache, connection: conn.Connection, sql: Str, parameters: List[value.Value], limits: transaction.Limits) -> Result[CachedExecution, failure.DbError] {
  let prepared = prepare_cached(cache, sql, connection.schema.cookie, limits)?
  let execution = engine.execute(connection, prepared.prepared, parameters)?
  Ok(CachedExecution(cache: prepared.cache, execution: execution))
}
