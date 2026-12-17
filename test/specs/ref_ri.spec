# Checked references under concurrency: the target of a reference lives in a
# child table of the scoped class.

setup
{
  CREATE EXTENSION IF NOT EXISTS pg_objects;
  CREATE TABLE party (name text);
  CREATE TABLE org () INHERITS (party);
  SELECT objects.create_class('party');
  CREATE TABLE invoice (id int, payer objects.ref);
  CREATE TABLE memo (about objects.ref);
  SELECT objects.reference('invoice', 'payer', 'party');
  SELECT objects.reference('memo', 'about', 'party', on_delete => 'cascade');
  INSERT INTO org (self, name) VALUES (objects.make_ref('org', 1), 'acme');
  INSERT INTO org (self, name) VALUES (objects.make_ref('org', 2), 'bolt');
}

teardown
{
  DROP TABLE invoice, memo, party CASCADE;
}

session s1
step s1b	{ BEGIN; }
step s1brr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM invoice; }
step s1ins	{ INSERT INTO invoice VALUES (1, objects.make_ref('org', 1)); }
step s1upd	{ UPDATE invoice SET payer = objects.make_ref('org', 1) WHERE id = 0; }
step s1memo	{ INSERT INTO memo VALUES (objects.make_ref('org', 1)); }
step s1c	{ COMMIT; }
step s1r	{ ROLLBACK; }
step s1chk	{ SELECT (SELECT count(*) FROM invoice i WHERE i.payer IS NOT NULL AND NOT objects.ref_exists(i.payer)) AS dangling_invoices,
			         (SELECT count(*) FROM memo m WHERE NOT objects.ref_exists(m.about)) AS dangling_memos; }

session s2
setup		{ INSERT INTO invoice VALUES (0, objects.make_ref('org', 2)); }
step s2b	{ BEGIN; }
step s2brr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM invoice; }
step s2bser	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT count(*) FROM invoice; }
step s2del	{ DELETE FROM party WHERE name = 'acme'; }
step s2c	{ COMMIT; }
step s2r	{ ROLLBACK; }

# insert a referrer, then delete the target
permutation s1b s1ins s2b s2del s1c s2c s1chk
permutation s1b s1ins s2b s2del s1r s2c s1chk
permutation s1b s1upd s2b s2del s1c s2c s1chk
# delete the target, then insert a referrer
permutation s2b s2del s1b s1ins s2c s1c s1chk
permutation s2b s2del s1b s1ins s2r s1c s1chk
# a transaction-snapshot deleter must notice a referrer it cannot see
permutation s2brr s1b s1ins s1c s2del s2c s1chk
permutation s2bser s1b s1ins s1c s2del s2c s1chk
# a transaction-snapshot referrer must notice that its target is gone
permutation s1brr s2b s2del s2c s1ins s1c s1chk
# cascade
permutation s1b s1memo s2b s2del s1c s2c s1chk
permutation s2b s2del s1b s1memo s2c s1c s1chk
permutation s2brr s1b s1memo s1c s2del s2c s1chk
