-- Synthetic replay for boxes (XSH sqlite module), following its migration sequence.
-- Values are synthetic; no user data or private literals are copied.

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA busy_timeout = 5000;
PRAGMA user_version = 0;

-- migration 1
CREATE TABLE environments (
  id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, isolation TEXT NOT NULL, state TEXT NOT NULL,
  template TEXT NOT NULL, template_body TEXT NOT NULL, created_ms INTEGER NOT NULL);
CREATE TABLE operations (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('new', 'rm')), name TEXT NOT NULL,
  environment_id TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')),
  started_ms INTEGER NOT NULL, finished_ms INTEGER);
CREATE UNIQUE INDEX one_open_operation ON operations (name) WHERE result IS NULL;

INSERT INTO environments VALUES ('env-1', 'box-one', 'shared', 'running', 'synthetic', '{}', 1);
INSERT INTO operations VALUES ('op-1', 'new', 'box-one', 'env-1', NULL, 1, NULL);
PRAGMA user_version = 1;

-- migration 2
ALTER TABLE operations RENAME TO old_operations;
CREATE TABLE operations (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('new', 'rm', 'stop')), name TEXT NOT NULL,
  environment_id TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')),
  started_ms INTEGER NOT NULL, finished_ms INTEGER);
INSERT INTO operations SELECT * FROM old_operations;
DROP TABLE old_operations;
CREATE UNIQUE INDEX one_open_operation ON operations (name) WHERE result IS NULL;
CREATE TABLE jobs (
  environment_id TEXT NOT NULL REFERENCES environments (id), number INTEGER NOT NULL, command TEXT NOT NULL,
  killed INTEGER NOT NULL DEFAULT 0 CHECK (killed IN (0, 1)), started_ms INTEGER NOT NULL,
  PRIMARY KEY (environment_id, number));
PRAGMA user_version = 2;

-- migration 3
CREATE TABLE snapshots (
  id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, environment TEXT NOT NULL, isolation TEXT NOT NULL,
  template TEXT NOT NULL, template_body TEXT NOT NULL, created_ms INTEGER NOT NULL);
ALTER TABLE operations RENAME TO old_operations;
CREATE TABLE operations (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')),
  started_ms INTEGER NOT NULL, finished_ms INTEGER);
INSERT INTO operations SELECT id, kind, result, started_ms, finished_ms FROM old_operations;
CREATE TABLE claims (
  subject TEXT NOT NULL CHECK (subject IN ('environment', 'snapshot')), name TEXT NOT NULL, id TEXT NOT NULL,
  operation_id TEXT NOT NULL REFERENCES operations (id), PRIMARY KEY (subject, name));
INSERT INTO claims SELECT 'environment', name, environment_id, id FROM old_operations WHERE result IS NULL;
DROP TABLE old_operations;
PRAGMA user_version = 3;

-- migration 4
ALTER TABLE operations ADD COLUMN made TEXT NOT NULL DEFAULT '';
PRAGMA user_version = 4;

PRAGMA user_version;
BEGIN IMMEDIATE;
INSERT INTO operations (id, kind, result, started_ms, finished_ms, made)
VALUES ('op-2', 'new', 'done', 2, 3, 'synthetic');
INSERT INTO claims (subject, name, id, operation_id) VALUES ('environment', 'box-two', 'env-2', 'op-2');
INSERT INTO environments (id, name, isolation, state, template, template_body, created_ms)
VALUES ('env-2', 'box-two', 'shared', 'running', 'synthetic', '{}', 2);
COMMIT;

SELECT kind FROM operations WHERE id = 'op-2' AND result IS NULL;
SELECT subject, name, id FROM claims WHERE operation_id = 'op-2' ORDER BY subject, name;
SELECT operation_id FROM claims WHERE subject = 'environment' AND name = 'box-two';
UPDATE operations SET result = 'done', made = 'synthetic', finished_ms = 4 WHERE id = 'op-2';
DELETE FROM operations WHERE finished_ms < 0;
SELECT id FROM operations WHERE result IS NULL;
SELECT 1 FROM operations WHERE id = 'op-2';

INSERT INTO operations (id, kind, started_ms) VALUES ('op-3', 'new', 5);
INSERT INTO claims (subject, name, id, operation_id) VALUES ('snapshot', 'snap-one', 'snap-1', 'op-3');
INSERT INTO snapshots VALUES ('snap-1', 'snap-one', 'env-1', 'shared', 'synthetic', '{}', 5);
INSERT INTO jobs (environment_id, number, command, started_ms) VALUES ('env-1', 1, 'echo synthetic', 5);
SELECT COALESCE(MAX(number), 0) + 1 FROM jobs WHERE environment_id = 'env-1';
UPDATE jobs SET killed = 1 WHERE environment_id = 'env-1' AND number = 1;
SELECT number, command, killed, started_ms FROM jobs WHERE environment_id = 'env-1' ORDER BY number;
SELECT number, command, killed, started_ms FROM jobs WHERE environment_id = 'env-1' ORDER BY number LIMIT 1;
SELECT name FROM environments UNION SELECT name FROM claims WHERE subject = 'environment' ORDER BY 1;
SELECT name, id, isolation, state, template, created_ms FROM environments ORDER BY name;
SELECT name, id, environment, isolation, template, created_ms FROM snapshots ORDER BY name;
SELECT template, template_body FROM environments WHERE id = 'env-1';
UPDATE environments SET state = 'stopped' WHERE id = 'env-1';
UPDATE environments SET state = 'running' WHERE name = 'box-one';

DELETE FROM jobs WHERE environment_id = 'env-1';
DELETE FROM claims WHERE operation_id = 'op-3';
DELETE FROM operations WHERE id = 'op-3';

PRAGMA busy_timeout;
PRAGMA busy_timeout = 0;
BEGIN IMMEDIATE;
UPDATE environments SET state = 'stopped' WHERE id = 'env-1';
ROLLBACK;
PRAGMA busy_timeout = 5000;
PRAGMA busy_timeout;

SELECT count(*) FROM environments;
PRAGMA journal_mode;
PRAGMA synchronous;
PRAGMA user_version;