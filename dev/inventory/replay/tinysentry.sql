-- Synthetic replay for tinysentry (Taskbroker SQLite receipts via sqlite3 CLI).
-- Values are synthetic; no user data or private literals are copied.

PRAGMA trusted_schema = OFF;

CREATE TABLE _sqlx_migrations (version INTEGER PRIMARY KEY, success INTEGER);
INSERT INTO _sqlx_migrations VALUES (1, 1), (2, 1), (3, 1), (4, 1), (5, 1), (6, 1);
CREATE TABLE inflight_taskactivations (
  id TEXT PRIMARY KEY, partition INTEGER, offset INTEGER, taskname TEXT, status TEXT
);

BEGIN IMMEDIATE;

CREATE TABLE IF NOT EXISTS tinysentry_receipts (
  sequence INTEGER PRIMARY KEY,
  id TEXT NOT NULL,
  partition INTEGER NOT NULL,
  offset INTEGER NOT NULL,
  taskname TEXT NOT NULL,
  replays INTEGER NOT NULL DEFAULT 0,
  UNIQUE (id, partition, offset, taskname)
) STRICT;

SELECT id, taskname, partition, offset, status FROM inflight_taskactivations LIMIT 0;
SELECT sequence, id, taskname, partition, offset, replays FROM tinysentry_receipts LIMIT 0;

DROP TRIGGER IF EXISTS tinysentry_record_retirement;
DROP TRIGGER IF EXISTS tinysentry_skip_replay;

CREATE TRIGGER tinysentry_record_retirement
AFTER DELETE ON inflight_taskactivations
WHEN OLD.status NOT IN ('Unspecified', 'Pending', 'Claimed', 'Failure', 'Retry', 'Delay')
BEGIN
  SELECT CASE WHEN OLD.status NOT IN ('Processing', 'Complete')
    THEN RAISE(ABORT, 'unexpected Taskbroker retirement status') END;
  INSERT INTO tinysentry_receipts(id, partition, offset, taskname)
  VALUES (OLD.id, OLD.partition, OLD.offset, OLD.taskname);
  DELETE FROM tinysentry_receipts WHERE sequence <= last_insert_rowid() - 65536;
END;

CREATE TRIGGER tinysentry_skip_replay
BEFORE INSERT ON inflight_taskactivations
BEGIN
  UPDATE tinysentry_receipts SET replays = replays + 1
  WHERE id = NEW.id AND partition = NEW.partition AND offset = NEW.offset
    AND taskname = NEW.taskname;
  SELECT CASE WHEN changes() > 0 THEN RAISE(IGNORE) END;
END;

COMMIT;

SELECT version, success FROM _sqlx_migrations ORDER BY version;

INSERT INTO inflight_taskactivations VALUES ('a', 0, 11, 'synthetic.save', 'Processing');
INSERT INTO inflight_taskactivations VALUES ('b', 0, 12, 'synthetic.save', 'Pending');
DELETE FROM inflight_taskactivations WHERE id = 'a';
DELETE FROM inflight_taskactivations;
SELECT count(*) FROM inflight_taskactivations;
SELECT count(*) FROM tinysentry_receipts;

INSERT INTO inflight_taskactivations VALUES ('a', 0, 11, 'synthetic.save', 'Processing');
INSERT INTO inflight_taskactivations VALUES ('a', 0, 11, 'synthetic.save', 'Pending')
  ON CONFLICT(id) DO NOTHING;
SELECT replays FROM tinysentry_receipts;

UPDATE inflight_taskactivations SET status = 'Processing' WHERE id = 'a';
DELETE FROM inflight_taskactivations WHERE id = 'a';
SELECT count(*), count(DISTINCT id), coalesce(sum(replays), 0)
FROM tinysentry_receipts WHERE partition = 0 AND offset >= 0 AND offset < 100 AND taskname = 'synthetic.save';

INSERT INTO inflight_taskactivations VALUES ('c', 0, 13, 'synthetic.save', 'Complete');
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10)
  INSERT INTO inflight_taskactivations SELECT printf('r%02d', i), 0, 100 + i, 'synthetic.batch', 'Complete' FROM n;
SELECT count(*), min(sequence), max(sequence) FROM tinysentry_receipts;

INSERT INTO inflight_taskactivations VALUES ('r011', 0, 111, 'synthetic.batch', 'Pending');
DELETE FROM inflight_taskactivations WHERE id = 'r011';
SELECT count(*) FROM inflight_taskactivations;

DELETE FROM inflight_taskactivations;
SELECT count(*) FROM tinysentry_receipts;

SELECT id FROM inflight_taskactivations ORDER BY id;
SELECT count(*) FROM inflight_taskactivations;

BEGIN IMMEDIATE;
DROP TRIGGER IF EXISTS tinysentry_skip_replay;
DROP TRIGGER IF EXISTS tinysentry_record_retirement;
DROP TABLE IF EXISTS tinysentry_receipts;
CREATE TABLE probe(n INTEGER) STRICT;
INSERT INTO probe VALUES (1), (2);
SELECT count(*) FROM probe;
COMMIT;