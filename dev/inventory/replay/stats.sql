-- Synthetic replay for stats (node:sqlite + Cloudflare Durable Objects SQLite).
-- Values are synthetic; no user data or private literals are copied.

PRAGMA busy_timeout = 1000;
PRAGMA locking_mode = EXCLUSIVE;
PRAGMA journal_mode = WAL;
PRAGMA synchronous = FULL;
PRAGMA page_count;
PRAGMA page_size;
PRAGMA cache_size;
PRAGMA cache_size = -4096;
PRAGMA synchronous = NORMAL;
PRAGMA synchronous = FULL;
PRAGMA cache_size = -2000;

CREATE TABLE IF NOT EXISTS hosts (
  host_id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  revoked_at_ms INTEGER,
  last_received_at_ms INTEGER,
  window_start_ms INTEGER NOT NULL DEFAULT 0,
  window_count INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE TABLE IF NOT EXISTS samples (
  host_id TEXT NOT NULL,
  boot_id TEXT NOT NULL,
  seq TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  received_at_ms INTEGER NOT NULL,
  mono_ms INTEGER NOT NULL,
  elapsed_ms INTEGER NOT NULL,
  delta TEXT NOT NULL DEFAULT '{}',
  payload TEXT NOT NULL,
  PRIMARY KEY (host_id, boot_id, seq)
) STRICT;

CREATE TABLE IF NOT EXISTS rollups (
  host_id TEXT NOT NULL,
  resolution TEXT NOT NULL,
  bucket_ms INTEGER NOT NULL,
  coverage_ms INTEGER NOT NULL,
  partial INTEGER NOT NULL,
  payload TEXT NOT NULL,
  PRIMARY KEY (host_id, resolution, bucket_ms)
) STRICT;

CREATE TABLE IF NOT EXISTS host_system (
  host_id TEXT PRIMARY KEY,
  reported_at_ms INTEGER NOT NULL,
  payload TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS host_history_versions (
  host_id TEXT PRIMARY KEY,
  version INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS rollup_pending_hours (
  host_id TEXT NOT NULL,
  hour_ms INTEGER NOT NULL,
  PRIMARY KEY (host_id, hour_ms)
) STRICT, WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS project_samples (
  project TEXT NOT NULL, metric TEXT NOT NULL, bucket_ms INTEGER NOT NULL, value REAL NOT NULL,
  PRIMARY KEY (project, metric, bucket_ms)
) STRICT, WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS project_hours (
  project TEXT NOT NULL, metric TEXT NOT NULL, hour_ms INTEGER NOT NULL, value REAL NOT NULL,
  PRIMARY KEY (project, metric, hour_ms)
) STRICT, WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS services (
  name TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL,
  host_ids TEXT NOT NULL,
  health_url TEXT,
  unit TEXT,
  created_at_ms INTEGER NOT NULL,
  ingest_token_hash TEXT,
  expected_producers INTEGER CHECK (expected_producers IS NULL OR expected_producers BETWEEN 1 AND 256)
) STRICT;

CREATE TABLE IF NOT EXISTS service_probe_results (
  service TEXT PRIMARY KEY,
  status TEXT NOT NULL CHECK (status IN ('ok', 'degraded', 'down')),
  http_status INTEGER,
  latency_ms INTEGER NOT NULL CHECK (latency_ms >= 0),
  at_ms INTEGER NOT NULL CHECK (at_ms >= 0),
  checks TEXT NOT NULL,
  reason TEXT
) STRICT;

CREATE TABLE IF NOT EXISTS service_probe_round (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  completed_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS service_probe_transitions (
  service TEXT NOT NULL,
  at_ms INTEGER NOT NULL CHECK (at_ms >= 0),
  status TEXT NOT NULL CHECK (status IN ('ok', 'degraded', 'down')),
  http_status INTEGER,
  reason TEXT,
  PRIMARY KEY (service, at_ms)
) STRICT;

CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL);

CREATE INDEX IF NOT EXISTS samples_by_time ON samples (host_id, at_ms);
CREATE INDEX IF NOT EXISTS samples_by_mono ON samples (host_id, boot_id, mono_ms);
CREATE INDEX IF NOT EXISTS rollups_by_time ON rollups (host_id, resolution, bucket_ms);
CREATE INDEX IF NOT EXISTS samples_by_received ON samples (received_at_ms);
CREATE INDEX IF NOT EXISTS rollups_by_expiry ON rollups (resolution, bucket_ms);
ALTER TABLE hosts ADD COLUMN retired_at_ms INTEGER;
ALTER TABLE hosts ADD COLUMN retired_reason TEXT;
CREATE INDEX IF NOT EXISTS hosts_active ON hosts (host_id) WHERE retired_at_ms IS NULL;

CREATE TABLE IF NOT EXISTS observe_external_events (
  service TEXT NOT NULL,
  event_id TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  event_at INTEGER NOT NULL,
  provenance TEXT NOT NULL CHECK (provenance = 'application'),
  payload TEXT NOT NULL,
  PRIMARY KEY (service, event_id)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_application_projection (
  service TEXT NOT NULL,
  event_at INTEGER NOT NULL,
  event_id TEXT NOT NULL,
  operation TEXT,
  outcome TEXT,
  duration_ms INTEGER,
  http_status INTEGER NOT NULL,
  PRIMARY KEY (service, event_at, event_id)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_application_rollups (
  service TEXT NOT NULL, resolution INTEGER NOT NULL CHECK (resolution IN (1000, 60000)),
  bucket INTEGER NOT NULL, operation_present INTEGER NOT NULL, operation TEXT NOT NULL,
  events INTEGER NOT NULL, failed INTEGER NOT NULL, cancelled INTEGER NOT NULL,
  requests INTEGER NOT NULL, request_duration_ms_sum INTEGER NOT NULL, request_duration_ms_max INTEGER NOT NULL,
  status2xx INTEGER NOT NULL, status3xx INTEGER NOT NULL, status4xx INTEGER NOT NULL, status5xx INTEGER NOT NULL,
  duration_ms_sum INTEGER NOT NULL, duration_ms_max INTEGER NOT NULL, first_at_ms INTEGER NOT NULL, last_at_ms INTEGER NOT NULL,
  PRIMARY KEY (service, resolution, bucket, operation_present, operation)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_counts (
  bucket_at INTEGER PRIMARY KEY,
  untraced INTEGER NOT NULL,
  flushes INTEGER NOT NULL,
  entries TEXT NOT NULL CHECK (json_valid(entries))
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_version_labels (
  version TEXT PRIMARY KEY,
  label TEXT,
  message TEXT,
  updated_at INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_rollout_shares (
  rollout_id TEXT NOT NULL,
  version TEXT NOT NULL,
  percent REAL NOT NULL,
  PRIMARY KEY (rollout_id, version)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_rollouts (
  id TEXT PRIMARY KEY, digest TEXT NOT NULL, at_ms INTEGER NOT NULL, source TEXT NOT NULL, message TEXT NOT NULL
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_operations (
  bucket_at INTEGER NOT NULL, version TEXT NOT NULL, operation TEXT NOT NULL,
  workload_class TEXT NOT NULL DEFAULT '',
  count INTEGER NOT NULL, failed INTEGER NOT NULL,
  cpu_ms_sum INTEGER NOT NULL, wall_ms_sum INTEGER NOT NULL,
  rows_read INTEGER, rows_written INTEGER, statements INTEGER,
  PRIMARY KEY (bucket_at, version, operation, workload_class)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_invocations (
  key TEXT PRIMARY KEY,
  digest TEXT NOT NULL,
  observed_at INTEGER NOT NULL,
  event_at INTEGER NOT NULL,
  version TEXT,
  stage TEXT NOT NULL CHECK (stage IN ('worker', 'object')),
  route TEXT,
  operation TEXT,
  outcome TEXT,
  failed INTEGER NOT NULL,
  cpu_ms INTEGER NOT NULL,
  wall_ms INTEGER NOT NULL,
  rows_read INTEGER,
  rows_written INTEGER,
  statements INTEGER,
  trace_id TEXT
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_issues (
  fingerprint TEXT PRIMARY KEY, name TEXT NOT NULL, operation TEXT, frame TEXT,
  state TEXT NOT NULL CHECK (state IN ('open', 'resolved')),
  occurrence_total INTEGER NOT NULL DEFAULT 0
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS observe_occurrences (
  id INTEGER PRIMARY KEY, invocation_key TEXT NOT NULL, ordinal INTEGER NOT NULL, fingerprint TEXT NOT NULL,
  observed_at INTEGER NOT NULL, propagated INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS observe_external_events_trace ON observe_external_events (json_extract(payload, '$.trace.traceId'))
  WHERE json_extract(payload, '$.trace.traceId') IS NOT NULL;
CREATE INDEX IF NOT EXISTS observe_invocations_trace ON observe_invocations (trace_id) WHERE trace_id IS NOT NULL;

CREATE VIEW IF NOT EXISTS observe_count_entries AS
  SELECT c.bucket_at AS bucket_at,
    json_extract(e.value, '$.version') AS version,
    json_extract(e.value, '$.stage') AS stage,
    json_extract(e.value, '$.outcome') AS outcome,
    json_extract(e.value, '$.route') AS route,
    json_extract(e.value, '$.operation') AS operation,
    json_extract(e.value, '$.kept') AS kept,
    json_extract(e.value, '$.sampledOut') AS sampled_out,
    json_extract(e.value, '$.cpuMsSum') AS cpu_ms_sum,
    json_extract(e.value, '$.wallMsSum') AS wall_ms_sum,
    COALESCE(json_extract(e.value, '$.rowAccounts'), 0) AS row_accounts,
    COALESCE(json_extract(e.value, '$.rowsRead'), 0) AS rows_read,
    COALESCE(json_extract(e.value, '$.rowsWritten'), 0) AS rows_written,
    COALESCE(json_extract(e.value, '$.statements'), 0) AS statements,
    COALESCE(json_extract(e.value, '$.workLagCount'), 0) AS work_lag_count,
    COALESCE(json_extract(e.value, '$.workLagMsMax'), 0) AS work_lag_ms_max,
    COALESCE(json_extract(e.value, '$.workLagMsSum'), 0) AS work_lag_ms_sum
  FROM observe_counts c, json_each(c.entries) e;

CREATE TRIGGER observe_projection_delete AFTER DELETE ON observe_external_events
BEGIN
  DELETE FROM observe_application_projection WHERE service = OLD.service AND event_at = OLD.event_at AND event_id = OLD.event_id;
END;
CREATE TRIGGER observe_projection_insert AFTER INSERT ON observe_external_events
BEGIN
  INSERT INTO observe_application_projection (service, event_at, event_id, operation, outcome, duration_ms, http_status)
  VALUES (NEW.service, NEW.event_at, NEW.event_id,
    json_extract(NEW.payload, '$.operation'), json_extract(NEW.payload, '$.outcome'), json_extract(NEW.payload, '$.durationMs'),
    COALESCE(CASE WHEN json_type(NEW.payload, '$.work.http_status') = 'integer'
      AND json_extract(NEW.payload, '$.work.http_status') BETWEEN 100 AND 599
      THEN json_extract(NEW.payload, '$.work.http_status') END, 0));
END;
CREATE TRIGGER observe_projection_update AFTER UPDATE ON observe_external_events
BEGIN
  DELETE FROM observe_application_projection WHERE service = OLD.service AND event_at = OLD.event_at AND event_id = OLD.event_id;
  INSERT INTO observe_application_projection (service, event_at, event_id, operation, outcome, duration_ms, http_status)
  VALUES (NEW.service, NEW.event_at, NEW.event_id,
    json_extract(NEW.payload, '$.operation'), json_extract(NEW.payload, '$.outcome'), json_extract(NEW.payload, '$.durationMs'),
    COALESCE(CASE WHEN json_type(NEW.payload, '$.work.http_status') = 'integer'
      AND json_extract(NEW.payload, '$.work.http_status') BETWEEN 100 AND 599
      THEN json_extract(NEW.payload, '$.work.http_status') END, 0));
END;

INSERT INTO schema_version (version) VALUES (15);
SELECT version FROM schema_version LIMIT 1;
UPDATE schema_version SET version = 16 WHERE version = 15;
INSERT INTO schema_version (version) VALUES (17);

INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('host-1', 'synthetic-host', 'hash', 1);
INSERT OR IGNORE INTO host_history_versions (host_id, version) SELECT host_id, 0 FROM hosts;
INSERT INTO host_history_versions (host_id, version) VALUES ('host-1', 1) ON CONFLICT (host_id) DO UPDATE SET version = excluded.version;
INSERT INTO rollup_pending_hours VALUES ('host-1', 1000) ON CONFLICT DO NOTHING;
INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload)
VALUES ('host-1', 'boot-1', '1', 1000, 1005, 10, 10, '{"cpu":1}', '{"synthetic":true}');
INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload)
VALUES ('host-1', 'boot-1', '2', 2000, 2005, 20, 20, '{}', '{}');
INSERT INTO project_samples VALUES ('proj', 'cpu', 1000, 0.5) ON CONFLICT DO UPDATE SET value = excluded.value;
INSERT INTO project_hours VALUES ('proj', 'cpu', 1000, 1.5) ON CONFLICT DO UPDATE SET value = excluded.value;
INSERT INTO host_system VALUES ('host-1', 1, '{"os":"synthetic"}');
INSERT INTO services (name, token_hash, host_ids, created_at_ms) VALUES ('svc', 'hash', '["host-1"]', 1);
INSERT INTO service_probe_results VALUES ('svc', 'ok', 200, 5, 1, '{"http":true}', NULL)
ON CONFLICT (service) DO UPDATE SET status = excluded.status, at_ms = excluded.at_ms;
INSERT INTO service_probe_round VALUES (1, 1) ON CONFLICT (id) DO UPDATE SET completed_at_ms = excluded.completed_at_ms;
INSERT INTO service_probe_transitions VALUES ('svc', 1, 'ok', 200, NULL) ON CONFLICT DO NOTHING;

INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload)
VALUES ('host-1', '1m', 1000, 60000, 0, '{"cpu":1}')
ON CONFLICT (host_id, resolution, bucket_ms) DO UPDATE SET coverage_ms = excluded.coverage_ms, partial = excluded.partial, payload = excluded.payload;

INSERT INTO observe_version_labels (version, label, message, updated_at) VALUES ('v1', 'synthetic', 'release', 1)
ON CONFLICT (version) DO UPDATE SET label = excluded.label, updated_at = excluded.updated_at;
INSERT INTO observe_rollout_shares VALUES ('roll-1', 'v1', 0.5), ('roll-1', 'v2', 0.5) ON CONFLICT DO NOTHING;
INSERT INTO observe_rollouts VALUES ('roll-1', 'digest', 1, 'synthetic', 'message') ON CONFLICT (id) DO NOTHING;
INSERT INTO observe_counts (bucket_at, untraced, flushes, entries)
VALUES (1000, 0, 1, '[{"version":"v1","stage":"worker","outcome":"ok","route":"/synthetic","operation":"op","kept":2,"sampledOut":1,"cpuMsSum":1,"wallMsSum":2,"workLagCount":0,"workLagMsMax":0,"workLagMsSum":0}]')
ON CONFLICT (bucket_at) DO UPDATE SET entries = excluded.entries;
INSERT INTO observe_operations VALUES (1000, 'v1', 'op', '', 2, 0, 1, 2, 10, 5, 3) ON CONFLICT DO NOTHING;
INSERT INTO observe_invocations (key, digest, observed_at, event_at, version, stage, route, operation, outcome, failed, cpu_ms, wall_ms, trace_id)
VALUES ('inv-1', 'digest', 1000, 1000, 'v1', 'worker', '/synthetic', 'op', 'ok', 0, 1, 2, 'trace-1');
INSERT INTO observe_issues (fingerprint, name, operation, frame, state) VALUES ('fp-1', 'synthetic', 'op', 'frame', 'open')
ON CONFLICT (fingerprint) DO UPDATE SET occurrence_total = occurrence_total + 1;
INSERT INTO observe_occurrences (invocation_key, ordinal, fingerprint, observed_at) VALUES ('inv-1', 0, 'fp-1', 1000);
INSERT INTO observe_external_events (service, event_id, received_at, event_at, provenance, payload)
VALUES ('svc', 'evt-1', 1000, 1000, 'application', '{"operation":"op","outcome":"ok","durationMs":5,"work":{"http_status":200},"trace":{"traceId":"trace-1"}}');
UPDATE observe_external_events SET payload = json_set(payload, '$.outcome', 'failed') WHERE service = 'svc' AND event_id = 'evt-1';
SELECT service, event_at, event_id, operation, outcome, duration_ms, http_status FROM observe_application_projection;
SELECT count(*), sum(kept), sum(sampled_out) FROM observe_count_entries WHERE version = 'v1' GROUP BY version;
SELECT version, label FROM observe_version_labels WHERE version IN (SELECT value FROM json_each('["v1","v2"]'));
SELECT stage, label, i.version, COUNT(*) AS n FROM observe_invocations i JOIN observe_version_labels l ON l.version = i.version WHERE observed_at > 0 GROUP BY stage, label, i.version;
SELECT json_extract(payload, '$.trace.traceId') FROM observe_external_events WHERE json_valid(payload);
SELECT payload->>'outcome' FROM observe_external_events;
SELECT json_type('{"a":1}'), json_array(1, 'x'), json_object('a', 1), json_group_array(value) FROM json_each('[1,2]');
SELECT name, version, last_seen_at FROM (SELECT 'svc' AS name, 'v1' AS version, 1 AS last_seen_at) WHERE last_seen_at > 0;
SELECT DISTINCT version FROM observe_invocations WHERE observed_at > 0 AND version IS NOT NULL;
SELECT route FROM observe_invocations WHERE observed_at = 1000 AND version = 'v1' AND stage = 'worker' AND outcome = 'ok';
SELECT partition, offset FROM (SELECT 0 AS partition, 1 AS offset) WHERE offset > 0;
SELECT id FROM observe_occurrences ORDER BY observed_at LIMIT 5 OFFSET 0;
SELECT id FROM observe_rollouts WHERE id IN (SELECT 'roll-1') ORDER BY at_ms;
SELECT json_each.value FROM json_each('["v1"]');
SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name;
PRAGMA table_info(services);
PRAGMA table_info(observe_issues);
PRAGMA table_info(observe_operations);
PRAGMA database_list;

BEGIN IMMEDIATE;
SAVEPOINT nested_0;
UPDATE hosts SET window_count = window_count + 1 WHERE host_id = 'host-1';
RELEASE nested_0;
COMMIT;

BEGIN IMMEDIATE;
SAVEPOINT nested_1;
DELETE FROM samples WHERE host_id = 'host-1';
ROLLBACK TO nested_1;
RELEASE nested_1;
COMMIT;

ATTACH DATABASE ':memory:' AS states;
CREATE TABLE states.r2CombinedStorage (bucketName TEXT, usageReportTimestamp TEXT, payloadSizeBytes INTEGER, objectCount INTEGER);
INSERT INTO states.r2CombinedStorage VALUES ('synthetic-bucket', '2026-01-01', 10, 1);
SELECT bucketName FROM states.r2CombinedStorage;

PRAGMA wal_checkpoint(TRUNCATE);
INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms)
VALUES ('svc', 1000, 1000, 1, 'op', 1, 0, 0, 1, 5, 5, 1, 0, 0, 0, 5, 5, 1000, 1000)
ON CONFLICT (service, resolution, bucket, operation_present, operation) DO UPDATE SET events = events + excluded.events;
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3)
SELECT i FROM n;
SELECT count(*) FROM observe_invocations;
PRAGMA integrity_check;