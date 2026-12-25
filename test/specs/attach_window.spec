# Two ways in which a delete could overlook a reference, or a reference its
# action, because the declaration it belongs to changed at the wrong moment.

setup
{
  CREATE EXTENSION IF NOT EXISTS pg_objects;
  CREATE TABLE thing (name text);
  SELECT objects.create_class('thing');
  INSERT INTO thing VALUES ('a'), ('b');
  CREATE TABLE use1 (id int, what objects.ref);
  CREATE TABLE use2 (id int, what objects.ref);
  SELECT objects.reference('use1', 'what', 'thing');
  SELECT objects.reference('use2', 'what', 'thing', on_delete => 'cascade', "deferrable" => true);
  CREATE TABLE both_uses () INHERITS (use1, use2);
}

teardown
{
  DROP TABLE use1, use2, thing CASCADE;
}

session s1
setup		{ SET client_min_messages = warning; }
step s1b	{ BEGIN; }
step s1child	{ CREATE TABLE use1_c () INHERITS (use1); }
step s1ins	{ INSERT INTO use1_c SELECT 1, self FROM thing WHERE name = 'a'; }
step s1c	{ COMMIT; }
step s1fill	{ INSERT INTO both_uses SELECT 1, self FROM thing WHERE name = 'a'; }
step s1unref	{ SELECT objects.unreference('use1', 'what'); }
step s1chk	{ SELECT (SELECT count(*) FROM thing) AS things,
			         (SELECT count(*) FROM use1 u WHERE NOT objects.ref_exists(u.what)) AS dangling; }

session s2
step s2b	{ BEGIN; SET CONSTRAINTS ALL DEFERRED; }
step s2del	{ DELETE FROM thing WHERE name = 'a'; }
step s2delb	{ DELETE FROM thing WHERE name = 'b'; }
step s2c	{ COMMIT; }

# A table comes under a checked reference while it is empty, and is filled by
# the same transaction.  When that commits, its rows can be seen a moment
# before other sessions are told of the new table: so deletes wait from the
# start, whatever they delete.
permutation s1b s1child s2delb s1ins s1c s1chk
permutation s1b s1child s1ins s2del s1c s1chk
# Of a delete's two halves, one restricts and one acts, each by what it finds
# declared.  In between, another session lifts the restriction and leaves the
# action: each half would take the reference to be the other's.
permutation s1fill s2b s2del s1unref s2c s1chk
