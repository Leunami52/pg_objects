-- Dereferences planned as joins.
SET search_path = public, objects;
SET max_parallel_workers_per_gather = 0;

CREATE TABLE town (tname text, pop int);
SELECT create_class('town');
CREATE TABLE cust (name text, home ref);
SELECT create_class('cust');
CREATE TABLE gold (level int) INHERITS (cust);
SELECT reference('cust', 'home', 'town', checked => false);

-- (3000 rows per class; a run under debug_discard_caches, where every row
-- costs a reload of the catalogs, can set regress.rows lower: the expected
-- output for 120 is planner_1.out)
SELECT coalesce(nullif(current_setting('regress.rows', true), ''), '3000')::int AS n \gset
INSERT INTO town (tname, pop) SELECT 't' || g, g * 10 FROM generate_series(1, 50) g;
INSERT INTO cust (name, home) SELECT 'c' || g, make_ref('town', 1 + g % 60) FROM generate_series(1, :n) g;
INSERT INTO gold (name, home, level) SELECT 'g' || g, make_ref('town', 1 + g % 50), g % 5 FROM generate_series(1, :n) g;
CREATE TABLE sale AS
	SELECT g AS id, CASE WHEN g % 100 = 0 THEN NULL
						 WHEN g % 101 = 0 THEN make_ref('cust', 999999)
						 WHEN g % 103 = 0 THEN make_ref('town', 1)
						 ELSE s.self END AS buyer, g % 7 AS qty
	FROM (SELECT row_number() OVER (ORDER BY name) AS g, self FROM cust) s;
ALTER TABLE sale ADD PRIMARY KEY (id);
ANALYZE town, cust, gold, sale;

-- many rows dereferenced: a join is cheaper
EXPLAIN (COSTS OFF) SELECT sum(length((buyer::cust).name)) FROM sale;
-- few rows dereferenced: probing is cheaper
EXPLAIN (COSTS OFF) SELECT (buyer::cust).name FROM sale WHERE id = 42;
-- the setting overrides the choice
SET pg_objects.deref_join = off;
EXPLAIN (COSTS OFF) SELECT sum(length((buyer::cust).name)) FROM sale;
SET pg_objects.deref_join = on;
EXPLAIN (COSTS OFF) SELECT (buyer::cust).name FROM sale WHERE id = 42;
-- a path over two references becomes two joins; equal dereferences share one
EXPLAIN (COSTS OFF)
SELECT id, (buyer::cust).name, ((buyer::cust).home::town).tname, ((buyer::cust).home::town).pop FROM sale;
-- narrowing to a subclass joins only that subclass
EXPLAIN (COSTS OFF) SELECT count((buyer::gold).level) FROM sale;
-- a dereference in WHERE lets the planner turn the outer join into an inner join
EXPLAIN (COSTS OFF) SELECT id FROM sale WHERE (buyer::cust).name = 'g77';
-- not rewritten: nothing to join against, row locks, volatile or aggregated references
EXPLAIN (COSTS OFF) SELECT (make_ref('cust', 1)::cust).name;
EXPLAIN (COSTS OFF) SELECT (buyer::cust).name FROM sale WHERE id < 3 FOR UPDATE;
EXPLAIN (COSTS OFF) SELECT ((CASE WHEN random() < 2 THEN buyer END)::cust).name FROM sale;
EXPLAIN (COSTS OFF) SELECT (max(buyer)::cust).name FROM sale;
EXPLAIN (COSTS OFF) SELECT (buyer::cust).name, count(*) FROM sale GROUP BY buyer;
-- rewritten inside subqueries, CTEs and under grouping
EXPLAIN (COSTS OFF) SELECT (buyer::cust).name, count(*) FROM sale GROUP BY 1;
EXPLAIN (COSTS OFF) SELECT * FROM (SELECT id, (buyer::cust).name AS n FROM sale OFFSET 0) s WHERE n LIKE 'g%';
EXPLAIN (COSTS OFF) SELECT id FROM sale s WHERE EXISTS (SELECT FROM sale s2 WHERE (s2.buyer::cust).name = 'c' || s.id);
RESET pg_objects.deref_join;

-- both strategies must agree on every query shape
CREATE FUNCTION both_ways(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
	a text;
	b text;
BEGIN
	SET LOCAL pg_objects.deref_join = off;
	EXECUTE 'SELECT md5(string_agg(t::text, E''\n'' ORDER BY t::text)) || '' '' || count(*) FROM (' || q || ') t' INTO a;
	SET LOCAL pg_objects.deref_join = on;
	EXECUTE 'SELECT md5(string_agg(t::text, E''\n'' ORDER BY t::text)) || '' '' || count(*) FROM (' || q || ') t' INTO b;
	RESET pg_objects.deref_join;
	IF a IS DISTINCT FROM b THEN
		RETURN 'MISMATCH: ' || coalesce(a, 'null') || ' vs ' || coalesce(b, 'null');
	END IF;
	RETURN 'same, rows: ' || split_part(a, ' ', 2);
END $$;

SELECT both_ways($$ SELECT id, (buyer::cust).name FROM sale $$);
SELECT both_ways($$ SELECT id, buyer::cust FROM sale $$);
SELECT both_ways($$ SELECT id, buyer::gold, (buyer::gold).level FROM sale $$);
SELECT both_ways($$ SELECT id, (deref(buyer, NULL::cust)).name, (buyer::town).tname FROM sale $$);
SELECT both_ways($$ SELECT id, ((buyer::cust).home::town).tname, (((buyer::cust).home)::town).pop FROM sale $$);
SELECT both_ways($$ SELECT id FROM sale WHERE (buyer::cust).name LIKE 'g1%' $$);
SELECT both_ways($$ SELECT id FROM sale WHERE (buyer::cust).name IS NULL $$);
SELECT both_ways($$ SELECT id FROM sale WHERE buyer::cust IS NULL $$);
SELECT both_ways($$ SELECT id FROM sale WHERE ((buyer::cust).home::town).pop > 300 OR qty = 0 $$);
SELECT both_ways($$ SELECT (buyer::cust).name, count(*), sum(qty) FROM sale GROUP BY 1 $$);
SELECT both_ways($$ SELECT ((buyer::cust).home::town).tname AS t, count(*), max((buyer::gold).level) FROM sale GROUP BY 1 HAVING count(*) > 10 $$);
SELECT both_ways($$ SELECT qty, max((buyer::cust).name), count((buyer::gold).level) FROM sale GROUP BY qty HAVING min(((buyer::cust).home::town).pop) < 100 $$);
SELECT both_ways($$ SELECT DISTINCT ((buyer::cust).home::town).tname FROM sale $$);
SELECT both_ways($$ SELECT id, (buyer::cust).name FROM sale ORDER BY (buyer::cust).name NULLS FIRST, id LIMIT 25 $$);
SELECT both_ways($$ SELECT s.id, (s.buyer::cust).name, (s2.buyer::cust).name FROM sale s LEFT JOIN sale s2 ON s2.id = s.id + 3000 $$);
SELECT both_ways($$ SELECT s.id, (s2.buyer::cust).name FROM sale s LEFT JOIN sale s2 ON s2.id = s.id * 2 WHERE (s2.buyer::cust).name IS NULL $$);
SELECT both_ways($$ SELECT s.id, t.tname FROM sale s, town t WHERE (s.buyer::cust).home = t.self AND t.pop < 50 $$);
SELECT both_ways($$ SELECT id, rank() OVER (PARTITION BY ((buyer::cust).home::town).tname ORDER BY id) FROM sale $$);
SELECT both_ways($$ WITH w AS (SELECT id, (buyer::cust).name AS n FROM sale) SELECT * FROM w WHERE n < 'd' $$);
SELECT both_ways($$ SELECT id, (SELECT (s2.buyer::cust).name FROM sale s2 WHERE s2.id = s.id + 1) FROM sale s $$);
SELECT both_ways($$ SELECT id, (buyer::cust).name FROM sale UNION ALL SELECT id, ((buyer::cust).home::town).tname FROM sale $$);
SELECT both_ways($$ SELECT c.name, (c.home::town).tname, (s.buyer::cust).name FROM cust c LEFT JOIN sale s ON s.buyer = c.self $$);
SELECT both_ways($$ SELECT id, CASE WHEN qty > 3 THEN (buyer::cust).name ELSE ((buyer::cust).home::town).tname END FROM sale $$);
SELECT both_ways($$ SELECT id, (buyer::cust).name, generate_series(1, 2) FROM sale $$);

-- parameters and cached plans
PREPARE one(int) AS SELECT id, (buyer::cust).name, ((buyer::cust).home::town).tname FROM sale WHERE id = $1;
EXECUTE one(7);
EXECUTE one(7); EXECUTE one(7); EXECUTE one(7); EXECUTE one(7); EXECUTE one(7);
PREPARE many AS SELECT count((buyer::cust).name), count(((buyer::cust).home::town).tname) FROM sale;
EXECUTE many;
-- the plan follows the hierarchy
CREATE TABLE silver () INHERITS (cust);
INSERT INTO silver (name) VALUES ('s1');
INSERT INTO sale SELECT 100000, self, 1 FROM silver;
EXECUTE many;
ALTER TABLE cust ADD COLUMN vip boolean DEFAULT false;
EXECUTE many;
EXECUTE one(100000);

-- privileges: the join needs SELECT on the class, like any join
CREATE ROLE objects_test_planner;
GRANT USAGE ON SCHEMA objects TO objects_test_planner;
GRANT SELECT ON sale TO objects_test_planner;
SET ROLE objects_test_planner;
SET pg_objects.deref_join = on;
SELECT count((buyer::cust).name) FROM sale;
RESET ROLE;
-- row-level security: never joined behind the rewriter's back
ALTER TABLE cust ENABLE ROW LEVEL SECURITY;
EXPLAIN (COSTS OFF) SELECT count((buyer::cust).name) FROM sale;
ALTER TABLE cust DISABLE ROW LEVEL SECURITY;
RESET pg_objects.deref_join;
REVOKE ALL ON sale FROM objects_test_planner;
REVOKE ALL ON SCHEMA objects FROM objects_test_planner;
DROP ROLE objects_test_planner;
