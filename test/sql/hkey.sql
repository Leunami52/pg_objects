SET search_path = public, objects;

CREATE TABLE account (email text, region int, label text);
CREATE TABLE admin_account (level int) INHERITS (account);
INSERT INTO account VALUES ('a@x', 1, 'a'), (NULL, 1, 'anon');
INSERT INTO admin_account VALUES ('b@x', 1, 'b', 9);

-- the problem being solved: a plain unique constraint does not span the hierarchy
ALTER TABLE account ADD CONSTRAINT plain UNIQUE (email);
INSERT INTO admin_account VALUES ('a@x', 2, 'duplicate of a parent row', 1);
SELECT count(*) FROM account WHERE email = 'a@x';
DELETE FROM admin_account WHERE region = 2;
ALTER TABLE account DROP CONSTRAINT plain;

-- existing duplicates are detected
INSERT INTO admin_account VALUES ('a@x', 2, 'dup', 1);
SELECT create_key('account', 'email');
DELETE FROM admin_account WHERE label = 'dup';
SELECT create_key('account', 'nosuch');
SELECT create_key('account', 'email');
SELECT key_registry('account', 'email');
SELECT * FROM account_email_hkey ORDER BY email;

-- uniqueness across the hierarchy; NULLs are not keys
INSERT INTO admin_account VALUES ('a@x', 2, 'dup', 1);
INSERT INTO account VALUES ('b@x', 2, 'dup');
INSERT INTO account VALUES (NULL, 2, 'anon2');
UPDATE account SET email = 'b@x' WHERE email = 'a@x';
UPDATE account SET email = 'c@x' WHERE label = 'anon';
UPDATE account SET email = NULL WHERE label = 'anon2';
UPDATE account SET email = NULL WHERE email = 'c@x';
SELECT * FROM account_email_hkey ORDER BY email;

-- new subclasses participate
CREATE TABLE super_admin () INHERITS (admin_account);
INSERT INTO super_admin VALUES ('a@x', 3, 'dup', 1);
INSERT INTO super_admin VALUES ('s@x', 3, 's', 1);

-- a real foreign key into the hierarchy
CREATE TABLE session (email text REFERENCES account_email_hkey ON UPDATE CASCADE ON DELETE CASCADE, token text);
INSERT INTO session VALUES ('s@x', 't1'), ('a@x', 't2'), ('b@x', 't3');
INSERT INTO session VALUES ('nobody@x', 't4');
UPDATE account SET email = 'root@x' WHERE email = 's@x';
DELETE FROM account WHERE email = 'a@x';
SELECT * FROM session ORDER BY token;
SELECT * FROM account_email_hkey ORDER BY email;

-- truncating a table (and with it its subclasses) removes exactly their keys
TRUNCATE admin_account;
SELECT * FROM account_email_hkey ORDER BY email;
SELECT * FROM session ORDER BY token;
INSERT INTO admin_account VALUES ('b@x', 1, 'b again', 9);

-- composite keys
SELECT create_key('account', 'region', 'label');
INSERT INTO super_admin VALUES ('z@x', 1, 'b again', 1);
INSERT INTO super_admin VALUES ('z@x', 2, 'b again', 1);
SELECT * FROM account_region_label_hkey ORDER BY 1, 2;

-- an existing table that joins the hierarchy brings its keys along
CREATE TABLE guest_account (email text, region int, label text);
INSERT INTO guest_account VALUES ('g@x', 5, 'g');
ALTER TABLE guest_account INHERIT account;
SELECT * FROM account_email_hkey ORDER BY email;
CREATE TABLE clash_account (email text, region int, label text);
INSERT INTO clash_account VALUES ('g@x', 6, 'clash');
ALTER TABLE clash_account INHERIT account;
SELECT count(*) FROM pg_inherits WHERE inhrelid = 'clash_account'::regclass;

-- hierarchy keys combine with classes
SELECT create_class('account');
SELECT k.email, k.holder, (SELECT a.self FROM account a WHERE a.email = k.email) FROM account_email_hkey k ORDER BY 1;

SELECT drop_key('account', 'region', 'label');
SELECT drop_key('account', 'email');
DROP TABLE session;
SELECT drop_key('account', 'email');
INSERT INTO super_admin (email, region, label) VALUES ('b@x', 1, 'no longer checked');

-- dropping the hierarchy removes its key registry, unless a foreign key still needs it
CREATE TABLE doc (code text);
CREATE TABLE doc_x () INHERITS (doc);
SELECT create_key('doc', 'code');
CREATE TABLE doc_ref (code text REFERENCES doc_code_hkey);
DROP TABLE doc CASCADE;
SELECT relname FROM pg_class WHERE relname LIKE 'doc\_code\_hkey%' ORDER BY 1;
DROP TABLE doc_ref;
SELECT relname FROM pg_class WHERE relname LIKE 'doc\_code\_hkey%' ORDER BY 1;
SELECT proname FROM pg_proc WHERE proname = 'doc_code_hkey_sync';
SELECT evtname, evtevent FROM pg_event_trigger WHERE evtname LIKE 'objects%' ORDER BY 1;
