SET search_path = public, objects;

CREATE TABLE address (city text, zip text);
SELECT create_class('address');
CREATE TABLE customer (name text, addr ref);
SELECT create_class('customer');
CREATE TABLE vip (discount int) INHERITS (customer);
CREATE TABLE purchase (id int PRIMARY KEY, buyer ref, amount numeric);

INSERT INTO address (city, zip) VALUES ('Graz', '8010'), ('Wien', '1010');
INSERT INTO customer (name, addr) SELECT 'carl', self FROM address WHERE city = 'Graz';
INSERT INTO vip (name, addr, discount) SELECT 'vera', self, 15 FROM address WHERE city = 'Wien';
INSERT INTO purchase SELECT 1, self, 10 FROM customer WHERE name = 'carl';
INSERT INTO purchase SELECT 2, self, 20 FROM customer WHERE name = 'vera';
INSERT INTO purchase VALUES (3, 'customer:999', 30), (4, NULL, 40), (5, 'address:1', 50);

-- typed dereferencing: deref() and the per-class cast
SELECT id, (deref(buyer, NULL::customer)).name FROM purchase ORDER BY id;
SELECT id, (buyer::customer).name, (buyer::vip).discount FROM purchase ORDER BY id;
SELECT id, buyer::customer FROM purchase ORDER BY id;
-- a path of two references
SELECT id, ((buyer::customer).addr::address).city FROM purchase ORDER BY id;
-- late-bound access
SELECT id, buyer ->> 'name' AS name, buyer ->> 'discount' AS discount,
       buyer -> 'addr' ->> 'city' AS city, buyer ->> 'nosuch' AS nosuch
FROM purchase ORDER BY id;
SELECT buyer -> 'name' FROM purchase WHERE id = 1;
SELECT id, to_json(buyer) FROM purchase ORDER BY id;
SELECT id, ref_exists(buyer), is_of(buyer, 'customer'), is_of(buyer, 'vip') FROM purchase ORDER BY id;
SELECT deref(buyer, 1) FROM purchase;

-- dereferencing in WHERE, and aggregated by class
SELECT id FROM purchase WHERE (buyer::customer).name = 'vera';
SELECT ref_class(buyer), sum(amount) FROM purchase WHERE ref_exists(buyer) GROUP BY 1 ORDER BY ref_class(buyer)::text;

-- a subclass whose physical column order differs from its superclass
CREATE TABLE web (url text, name text, addr ref, self ref NOT NULL DEFAULT make_ref('web', 500),
                  CONSTRAINT customer_self_identity CHECK (ref_is_self(self, tableoid)));
ALTER TABLE web INHERIT customer;
INSERT INTO web (url, name) VALUES ('x.org', 'wes');
ALTER TABLE customer ADD COLUMN note text;
ALTER TABLE customer DROP COLUMN note;
ALTER TABLE customer ADD COLUMN tier int DEFAULT 1;
INSERT INTO purchase SELECT 6, self, 60 FROM web;
SELECT id, (buyer::customer).name, (buyer::customer).tier, buyer::customer FROM purchase ORDER BY id;
SELECT (buyer::web).url, buyer::web FROM purchase WHERE id = 6;

-- dereferencing within one statement sees one snapshot, and updates are followed
UPDATE customer SET name = upper(name);
SELECT id, (buyer::customer).name FROM purchase ORDER BY id;

-- privileges are those of the caller
CREATE ROLE objects_test_reader;
GRANT USAGE ON SCHEMA objects TO objects_test_reader;
GRANT SELECT ON purchase TO objects_test_reader;
SET ROLE objects_test_reader;
SELECT (buyer::customer).name FROM purchase WHERE id = 1;
SELECT buyer ->> 'name' FROM purchase WHERE id = 1;
RESET ROLE;
GRANT SELECT ON customer TO objects_test_reader;
ALTER TABLE customer ENABLE ROW LEVEL SECURITY;
SET ROLE objects_test_reader;
SELECT (buyer::customer).name FROM purchase WHERE id = 1;
RESET ROLE;
ALTER TABLE customer DISABLE ROW LEVEL SECURITY;
SET ROLE objects_test_reader;
SELECT (buyer::customer).name FROM purchase WHERE id = 1;
RESET ROLE;
REVOKE ALL ON purchase, customer FROM objects_test_reader;
REVOKE ALL ON SCHEMA objects FROM objects_test_reader;
DROP ROLE objects_test_reader;

-- prepared statements survive DDL on the hierarchy
PREPARE q AS SELECT id, (buyer::customer).name FROM purchase WHERE id = $1;
EXECUTE q(6);
ALTER TABLE customer ADD COLUMN extra text;
CREATE TABLE web2 () INHERITS (web);
INSERT INTO web2 (url, name) VALUES ('y.org', 'wim');
INSERT INTO purchase SELECT 7, self, 70 FROM web2;
EXECUTE q(6);
EXECUTE q(7);
DEALLOCATE q;
