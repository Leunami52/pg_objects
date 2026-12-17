-- Lifetime of the scans that dereferencing keeps open between calls.
-- An assert-enabled server turns any leaked or doubly released resource
-- into a failure here.
SET search_path = public, objects;

CREATE TABLE node (label text, next ref);
SELECT create_class('node');
CREATE TABLE node_a (a int) INHERITS (node);
CREATE TABLE node_b (b int) INHERITS (node);
CREATE TABLE node_c (c int) INHERITS (node);
CREATE TABLE node_d (d int) INHERITS (node);
CREATE TABLE node_e (e int) INHERITS (node);
CREATE TABLE node_u (u int) INHERITS (node);
INSERT INTO node (label) SELECT 'n' || g FROM generate_series(1, 50) g;
INSERT INTO node_a (label) SELECT 'a' || g FROM generate_series(1, 50) g;
INSERT INTO node_b (label) SELECT 'b' || g FROM generate_series(1, 50) g;
INSERT INTO node_c (label) SELECT 'c' || g FROM generate_series(1, 50) g;
INSERT INTO node_d (label) SELECT 'd' || g FROM generate_series(1, 50) g;
INSERT INTO node_e (label) SELECT 'e' || g FROM generate_series(1, 50) g;
INSERT INTO node_u (label) SELECT 'u' || g FROM generate_series(1, 50) g;
CREATE TABLE link AS SELECT row_number() OVER (ORDER BY label) AS id, self AS target, label FROM node;

-- more classes in one query than a call site caches, interleaved
SELECT count(*), count(DISTINCT (target::node).label), bool_and((target::node).label = label) FROM link;
SELECT count(*) FROM link WHERE target ->> 'label' = label AND ref_exists(target);

-- an error in the middle of a query
SELECT (target::node).label, 1 / (id - 20) FROM link ORDER BY id;
SELECT count((target::node).label) FROM link;

-- cursors across transaction end
BEGIN;
DECLARE c CURSOR FOR SELECT id, (target::node).label FROM link ORDER BY id;
FETCH 3 FROM c;
COMMIT;
BEGIN;
DECLARE c CURSOR FOR SELECT id, (target::node).label FROM link ORDER BY id;
FETCH 3 FROM c;
ROLLBACK;
BEGIN;
DECLARE h CURSOR WITH HOLD FOR SELECT id, (target::node).label FROM link ORDER BY id;
FETCH 2 FROM h;
COMMIT;
FETCH 2 FROM h;
CLOSE h;

-- a cursor opened before a savepoint that is rolled back, and one opened inside it
BEGIN;
DECLARE c1 CURSOR FOR SELECT id, target ->> 'label' FROM link ORDER BY id;
FETCH 1 FROM c1;
SAVEPOINT s;
DECLARE c2 CURSOR FOR SELECT id, (target::node).label FROM link ORDER BY id DESC;
FETCH 1 FROM c2;
FETCH 1 FROM c1;
ROLLBACK TO s;
FETCH 1 FROM c1;
SAVEPOINT s2;
FETCH 1 FROM c1;
RELEASE s2;
FETCH 1 FROM c1;
COMMIT;

-- PL/pgSQL keeps expression state for the whole transaction
CREATE FUNCTION label_of(r ref) RETURNS text LANGUAGE plpgsql AS $$
DECLARE result text;
BEGIN
	result := (r::node).label;
	RETURN result;
END $$;
BEGIN;
SELECT label_of(target) FROM link WHERE id = 1;
ALTER TABLE node ADD COLUMN weight int DEFAULT 7;
SELECT label_of(target) FROM link WHERE id = 1;
SELECT (target::node).weight FROM link WHERE id = 1;
CREATE INDEX ON node_a (label);
TRUNCATE node_e;
SELECT count(*) FROM link WHERE ref_exists(target);
ROLLBACK;
SELECT count(*) FROM link WHERE ref_exists(target);

-- subtransaction aborts while scans are cached at several levels
CREATE FUNCTION walk() RETURNS text LANGUAGE plpgsql AS $$
DECLARE
	r record;
	x text;
	ok int := 0;
	failed int := 0;
BEGIN
	FOR r IN SELECT id, target FROM link ORDER BY id LOOP
		BEGIN
			x := (r.target::node).label;
			IF r.id % 7 = 0 THEN
				RAISE EXCEPTION 'boom';
			END IF;
			x := r.target ->> 'label';
			ok := ok + 1;
		EXCEPTION WHEN OTHERS THEN
			failed := failed + 1;
		END;
	END LOOP;
	RETURN ok || ' ok, ' || failed || ' failed';
END $$;
SELECT walk();
SELECT walk(), count((target::node).label) FROM link;

-- a class that is created and dereferenced inside a subtransaction which aborts
BEGIN;
SAVEPOINT s;
CREATE TABLE node_tmp () INHERITS (node);
INSERT INTO node_tmp (label) VALUES ('tmp');
SELECT (self::node).label, self ->> 'label' FROM node_tmp;
ROLLBACK TO s;
SELECT count((target::node).label) FROM link;
COMMIT;

-- dropping a class right after dereferencing into it, in one transaction
BEGIN;
SELECT count((target::node).label) FROM link WHERE ref_class(target) = 'node_e'::regclass;
DROP TABLE node_e;
SELECT count((target::node).label) FROM link;
ROLLBACK;

-- dereferencing in parallel workers
SET debug_parallel_query = on;
SELECT count((target::node).label) FROM link;
RESET debug_parallel_query;

-- walking a chain of references
UPDATE node n SET next = (SELECT l2.target FROM link l1 JOIN link l2 ON l2.id = l1.id % 350 + 1 WHERE l1.target = n.self);
SELECT label, next ->> 'label' AS n1, next -> 'next' ->> 'label' AS n2, next -> 'next' -> 'next' ->> 'label' AS n3
FROM node WHERE label IN ('a1', 'u50', 'n25') ORDER BY label;
WITH RECURSIVE chain(hop, r) AS (
	SELECT 0, (SELECT self FROM node WHERE label = 'a1')
	UNION ALL
	SELECT hop + 1, r -> 'next' FROM chain WHERE hop < 400
)
SELECT count(*), count(DISTINCT r), min(r ->> 'label') FROM chain;

-- neither row-at-a-time cursors nor exception loops may accumulate scan memory
-- (20000 rounds; a run under debug_discard_caches can set regress.iterations lower)
SELECT coalesce(nullif(current_setting('regress.iterations', true), ''), '20000')::int AS iterations \gset
CREATE FUNCTION scan_memory_growth(mode text, n int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
	before bigint;
	after bigint;
	x text;
	r ref := (SELECT target FROM link WHERE id = 1);
BEGIN
	SELECT sum(used_bytes) INTO before FROM pg_backend_memory_contexts;
	IF mode = 'fetch' THEN
		-- FETCH as a utility command, as a client would send it
		FOR i IN 1 .. n LOOP
			EXECUTE 'FETCH 1 FROM big';
		END LOOP;
	ELSE
		FOR i IN 1 .. n LOOP
			BEGIN
				x := (r::node).label;
				x := r ->> 'label';
				RAISE EXCEPTION 'boom';
			EXCEPTION WHEN OTHERS THEN
				NULL;
			END;
		END LOOP;
	END IF;
	SELECT sum(used_bytes) INTO after FROM pg_backend_memory_contexts;
	RETURN CASE WHEN after - before < 4000000 THEN 'bounded' ELSE 'grew by ' || (after - before) END;
END $$;
BEGIN;
-- (which row comes first is up to the planner, so only show that it is right)
DECLARE big CURSOR FOR SELECT (l.target::node).label = l.label AS by_cast, l.target ->> 'label' = l.label AS by_arrow
	FROM link l, generate_series(1, 100);
FETCH 1 FROM big;
SELECT scan_memory_growth('fetch', :iterations);
MOVE 2000 IN big;
FETCH 1 FROM big;
COMMIT;
SELECT scan_memory_growth('abort', :iterations);

-- The scan must not keep memory of the per-row context (found by the fuzzer:
-- btree allocates its list of killed items on meeting a dead index entry,
-- during whichever call that happens; released after a cache invalidation
-- between rows, the scan then freed memory that was long gone).
SET pg_objects.deref_join = off;
CREATE TABLE gone (label text);
SELECT create_class('gone');
INSERT INTO gone (label) SELECT 'g' || g FROM generate_series(1, 20) g;
CREATE TABLE gone_link (r ref);
INSERT INTO gone_link SELECT self FROM gone;
DELETE FROM gone;
CREATE ROLE regress_obj_nobody;
CREATE FUNCTION touch_gone() RETURNS int LANGUAGE plpgsql AS $$
BEGIN
	GRANT SELECT ON gone TO regress_obj_nobody;
	REVOKE SELECT ON gone FROM regress_obj_nobody;
	RETURN 0;
END $$;
SELECT count(r ->> 'label') AS found, sum(touch_gone()) AS touched FROM gone_link;
DROP FUNCTION touch_gone();
DROP ROLE regress_obj_nobody;
DROP TABLE gone_link, gone;
RESET pg_objects.deref_join;
