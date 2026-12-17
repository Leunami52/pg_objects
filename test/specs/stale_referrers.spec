# A session that has its list of referencing tables cached deletes an object
# and has to wait for a row lock; the transaction it waits for has made a
# new referencing table (a child of one) and put a reference to that very
# object there.  Waiting for a row lock absorbs no invalidations, so the
# delete must bring its list up to date itself, or the reference dangles.

setup
{
  CREATE EXTENSION IF NOT EXISTS pg_objects;
  CREATE TABLE party (name text);
  CREATE TABLE org () INHERITS (party);
  SELECT objects.create_class('party');
  CREATE TABLE invoice (id int, payer objects.ref);
  SELECT objects.reference('invoice', 'payer', 'party');
  INSERT INTO org (self, name) VALUES (objects.make_ref('org', 1), 'acme');
  INSERT INTO org (self, name) VALUES (objects.make_ref('org', 2), 'temp');
}

teardown
{
  DROP TABLE invoice, party CASCADE;
}

session s1
step s1warm	{ DELETE FROM party WHERE name = 'temp'; }
step s1del	{ DELETE FROM party WHERE name = 'acme'; }
step s1chk	{ SELECT (SELECT count(*) FROM party) AS parties,
			         (SELECT count(*) FROM invoice i WHERE NOT objects.ref_exists(i.payer)) AS dangling; }

session s2
step s2b	{ BEGIN; }
step s2child	{ CREATE TABLE invoice_x () INHERITS (invoice);
			  INSERT INTO invoice_x VALUES (5, objects.make_ref('org', 1)); }
step s2c	{ COMMIT; }

permutation s1warm s2b s2child s1del s2c s1chk
