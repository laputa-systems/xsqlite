-- Synthetic replay for laputa (mirror, rusqlite 0.32 bundled).
-- Values are synthetic; no user data or private literals are copied.

PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS credentials (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  passkey TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS tokens (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  token_hash TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL DEFAULT 'cli',
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  last_used TEXT
);
CREATE TABLE IF NOT EXISTS sessions (
  id TEXT PRIMARY KEY,
  token TEXT,
  challenge TEXT,
  user_id TEXT,
  status TEXT NOT NULL DEFAULT 'pending',
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS browser_sessions (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  session_hash TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  expires_at TEXT NOT NULL DEFAULT (datetime('now', '+30 days'))
);
CREATE TABLE IF NOT EXISTS enrollment_authorizations (
  user_id TEXT PRIMARY KEY REFERENCES users(id),
  verifier TEXT NOT NULL UNIQUE,
  expires_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS registration_authority (
  session_id TEXT PRIMARY KEY REFERENCES sessions(id),
  kind TEXT NOT NULL,
  verifier TEXT NOT NULL
);

ALTER TABLE tokens ADD COLUMN expires_at TEXT;
ALTER TABLE browser_sessions ADD COLUMN authenticated_at TEXT;

INSERT INTO users (id, name) VALUES ('uid-1', 'synthetic-user');
INSERT INTO credentials (id, user_id, passkey) VALUES ('cred-1', 'uid-1', '{"synthetic":true}');
INSERT OR REPLACE INTO credentials (id, user_id, passkey) VALUES ('cred-1', 'uid-1', '{"synthetic":true,"v":2}');
INSERT OR REPLACE INTO enrollment_authorizations (user_id, verifier, expires_at)
VALUES ('uid-1', 'verifier-1', datetime('now', '+10 minutes'));

SELECT id, passkey FROM credentials WHERE user_id = 'uid-1';
SELECT id FROM users WHERE name = 'synthetic-user';
SELECT COUNT(*) FROM tokens WHERE user_id = 'uid-1';
SELECT EXISTS (SELECT 1 FROM enrollment_authorizations WHERE user_id = 'uid-1' AND verifier = 'verifier-1' AND datetime('now') < expires_at);

BEGIN;
INSERT INTO sessions (id, user_id, challenge) VALUES ('sess-1', 'uid-1', 'challenge-1');
INSERT INTO registration_authority (session_id, kind, verifier) VALUES ('sess-1', 'bootstrap', 'verifier-1');
COMMIT;

SELECT token FROM sessions WHERE token IS NOT NULL;
SELECT count(*) FROM sessions WHERE status = 'pending';
SELECT count(*) FROM sessions WHERE status = 'pending' AND user_id IS 'uid-1';
SELECT user_id FROM sessions WHERE id = 'sess-1' AND datetime('now') < datetime(created_at, '+10 minutes');

UPDATE sessions SET status = 'completed', challenge = NULL, token = NULL WHERE id = 'sess-1';
DELETE FROM registration_authority WHERE session_id = 'sess-1';
DELETE FROM enrollment_authorizations WHERE user_id = 'uid-1' AND verifier = (SELECT verifier FROM registration_authority WHERE session_id = 'sess-2' AND kind = 'bootstrap');
DELETE FROM enrollment_authorizations WHERE user_id = (SELECT id FROM users WHERE name = 'synthetic-user');

INSERT INTO tokens (id, user_id, token_hash, name) VALUES ('tok-1', 'uid-1', 'hash-1', 'cli');
UPDATE tokens SET expires_at = datetime('now', '+10 days') WHERE id = 'tok-1';
INSERT INTO browser_sessions (id, user_id, session_hash) VALUES ('bs-1', 'uid-1', 'cookie-hash-1');
UPDATE browser_sessions SET authenticated_at = datetime('now') WHERE session_hash = 'cookie-hash-1';
INSERT OR REPLACE INTO tokens (id, user_id, token_hash, name) VALUES ('tok-2', 'uid-1', 'hash-2', 'cli');

SELECT id, name, created_at, last_used, expires_at FROM tokens WHERE user_id = 'uid-1' ORDER BY created_at;
SELECT user_id FROM browser_sessions WHERE session_hash = 'cookie-hash-1' AND datetime('now') < expires_at
  AND authenticated_at IS NOT NULL AND datetime('now') < datetime(authenticated_at, '+10 minutes');
SELECT u.name FROM browser_sessions bs JOIN users u ON bs.user_id = u.id
  WHERE bs.session_hash = 'cookie-hash-1' AND datetime('now') < bs.expires_at;
SELECT u.name, 'credential', c.id, c.created_at FROM credentials c JOIN users u ON u.id = c.user_id
UNION ALL
SELECT u.name, 'token', t.id, t.created_at FROM tokens t JOIN users u ON u.id = t.user_id
ORDER BY 1, 2, 3;

SELECT EXISTS (SELECT 1 FROM sessions s JOIN registration_authority a ON a.session_id = s.id
  WHERE s.id = 'sess-1' AND s.user_id = 'uid-1' AND s.status = 'pending');

SELECT max(0, unixepoch(created_at, '+10 minutes') - unixepoch('now')) FROM sessions WHERE id = 'sess-1';
UPDATE tokens SET last_used = datetime('now') WHERE token_hash = 'hash-1';
DELETE FROM tokens WHERE id = 'tok-2' AND user_id = 'uid-1';
DELETE FROM browser_sessions WHERE session_hash = 'cookie-hash-1';
DELETE FROM sessions WHERE datetime('now') >= datetime(created_at, '+10 minutes');
DELETE FROM registration_authority WHERE session_id IN (SELECT id FROM sessions WHERE datetime('now') >= datetime(created_at, '+10 minutes'));
SELECT count(*) FROM sessions;

PRAGMA foreign_keys;
PRAGMA journal_mode;
PRAGMA integrity_check;
PRAGMA foreign_key_check;