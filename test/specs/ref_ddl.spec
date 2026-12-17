# Declaring a checked reference must not be overtaken by a concurrent delete
# of an object it validates, nor miss a subclass created concurrently.
setup
{
	CREATE EXTENSION IF NOT EXISTS pg_objects;
	CREATE TABLE dparent (name text);
	CREATE TABLE dchild () INHERITS (dparent);
	SELECT objects.create_class('dparent');
	INSERT INTO dchild (name) VALUES ('c1');
	CREATE TABLE dold (r objects.ref);
	SELECT objects.reference('dold', 'r', 'dparent');
	CREATE TABLE dnew (r objects.ref);
	INSERT INTO dnew SELECT self FROM dchild;
}
teardown
{
	DROP TABLE dold, dnew;
	DROP TABLE dparent CASCADE;
}

session s1
step s1b	{ BEGIN; }
step s1del	{ DELETE FROM dchild; }
step s1sub	{ CREATE TABLE dchild2 () INHERITS (dparent); }
step s1c	{ COMMIT; }

session s2
step s2ref	{ SELECT objects.reference('dnew', 'r', 'dparent'); }
step s2chk	{ SELECT count(*) AS dangling FROM dnew WHERE r IS NOT NULL AND NOT objects.ref_exists(r); }
step s2trg	{ SELECT count(*) AS guards FROM pg_trigger WHERE tgrelid = 'dchild2'::regclass AND tgname = 'objects_ref_guard'; }

permutation s1b s1del s2ref s1c s2chk
permutation s1b s1sub s2ref s1c s2trg
