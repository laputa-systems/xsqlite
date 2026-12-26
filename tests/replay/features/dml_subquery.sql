-- Subqueries in DML predicates, assignments, RETURNING and upserts, and WITH on INSERT SELECT.
CREATE TABLE u(id TEXT PRIMARY KEY, name TEXT);
CREATE TABLE s(id TEXT PRIMARY KEY, uid TEXT, status TEXT);
INSERT INTO u VALUES ('u1','a'),('u2','b');
INSERT INTO s VALUES ('s1','u1','pending'),('s2','u2','done');
DELETE FROM s WHERE uid = (SELECT id FROM u WHERE name = 'a');
SELECT count(*) FROM s;
DELETE FROM s WHERE id IN (SELECT id FROM s WHERE status = 'done');
SELECT count(*) FROM s;
UPDATE u SET name = (SELECT 'z' || count(*) FROM s) WHERE id = 'u2';
SELECT id, name FROM u ORDER BY id;
DELETE FROM s WHERE EXISTS (SELECT 1 FROM u WHERE u.id = s.uid);
SELECT id FROM u WHERE id IN (SELECT uid FROM s WHERE status = 'pending' AND s.uid = u.id);
INSERT INTO s VALUES ('s3','u1','x');
UPDATE s SET status = 'y' WHERE id = (SELECT 's3');
DELETE FROM s WHERE id = (SELECT 's3') RETURNING (SELECT 1);
CREATE TABLE n(i INT PRIMARY KEY, v TEXT);
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 4)
  INSERT INTO n SELECT i, printf('v%02d', i) FROM c;
SELECT i, v FROM n ORDER BY i;
INSERT INTO n VALUES (5, 'v') ON CONFLICT(i) DO UPDATE SET v = (SELECT 'w' || count(*) FROM n);
INSERT INTO n VALUES (5, 'v') ON CONFLICT(i) DO UPDATE SET v = excluded.v WHERE i IN (SELECT i FROM n WHERE i = 5);
SELECT i, v FROM n ORDER BY i;
INSERT INTO n VALUES ((SELECT 6), (SELECT 'six'));
SELECT i, v FROM n ORDER BY i;
WITH c AS (SELECT 9 AS i, 'nine' AS v) INSERT INTO n SELECT i, v FROM c;
SELECT count(*) FROM n;
