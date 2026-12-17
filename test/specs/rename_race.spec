# The SQL-level API builds its commands from table names.  A table that
# another session renames or drops while such a command waits must not be
# skipped or mistaken for another (found by the fuzzer: unreference() dropped
# one of a renamed child's two check triggers and silently kept the other).
# The API locks the tables by OID before it names them.

setup
{
	CREATE TABLE rn_target (name text);
	SELECT objects.create_class('rn_target');
	CREATE TABLE rn_holder (id int, t objects.ref);
	CREATE TABLE rn_kid () INHERITS (rn_holder);
	SELECT objects.reference('rn_holder', 't', 'rn_target');
	CREATE TABLE rn_keyed (code text);
	CREATE TABLE rn_keyed_kid () INHERITS (rn_keyed);
	CREATE TABLE rn_k2 (code text);
	SELECT objects.create_key('rn_k2', 'code');
	INSERT INTO rn_target (name) VALUES ('x');
	INSERT INTO rn_holder SELECT 1, self FROM rn_target;
}

teardown
{
	DROP TABLE IF EXISTS rn_kid, rn_kid2, rn_holder, rn_holder_old, rn_k2, rn_keyed_kid, rn_keyed_kid2, rn_keyed, rn_target CASCADE;
}

session s1
step s1_begin	{ BEGIN; }
step s1_rename	{ ALTER TABLE rn_kid RENAME TO rn_kid2; }
step s1_drop	{ DROP TABLE rn_kid; }
step s1_rename_keyed { ALTER TABLE rn_keyed_kid RENAME TO rn_keyed_kid2; }
step s1_drop_holder { DROP TABLE rn_holder CASCADE; }
step s1_insert	{ INSERT INTO rn_k2 VALUES ('a'); }
step s1_insert_null { INSERT INTO rn_k2 VALUES (NULL); }
step s1_read	{ SELECT count(*) FROM rn_k2; }
step s1_swap	{ ALTER TABLE rn_holder RENAME TO rn_holder_old; CREATE TABLE rn_holder (id int, t objects.ref); }
step s1_unref	{ SELECT objects.unreference('rn_holder', 't'); }
step s1_commit	{ COMMIT; }

session s2
step s2_unref	{ SELECT objects.unreference('rn_holder', 't'); }
step s2_dropkey	{ SELECT objects.drop_key('rn_k2', 'code'); }
step s2_delete	{ DELETE FROM rn_target; }
step s2_key		{ SELECT objects.create_key('rn_keyed', 'code'); }
step s2_triggers {
	SELECT c.relname, t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
	WHERE c.relname LIKE 'rn\_%' AND (t.tgname LIKE 'objects\_ref\_%check\_t' OR t.tgname LIKE 'objects\_hkey%')
	ORDER BY 1, 2;
}

# a child renamed while unreference() waits loses both triggers, not one
permutation s1_begin s1_rename s2_unref s1_commit s2_triggers
# a child dropped meanwhile is no obstacle
permutation s1_begin s1_drop s2_unref s1_commit s2_triggers
# a child renamed while create_key() waits gets its key triggers
permutation s1_begin s1_rename_keyed s2_key s1_commit s2_triggers
# the table itself dropped meanwhile: an ordinary error
permutation s1_begin s1_drop_holder s2_unref s1_commit
# drop_key() waits for a writer instead of deadlocking with it
permutation s1_begin s1_insert s2_dropkey s1_commit s2_triggers
# a referencing table swapped for a new one of the same name while a delete
# waits: the delete is judged against the table that holds the reference
permutation s1_begin s1_swap s2_delete s1_commit
# ... also behind a transaction that has only read the table, or written a
# row without a key (neither touches the registry), and writes a key next
permutation s1_begin s1_read s2_dropkey s1_insert s1_commit s2_triggers
permutation s1_begin s1_insert_null s2_dropkey s1_insert s1_commit s2_triggers
# the same swap when the delete's query has been planned before
permutation s2_delete s1_begin s1_swap s2_delete s1_commit
# a delete that waited for unreference() does not enforce the declaration
# that is gone (found in review: it acted on the list it had read before)
permutation s1_begin s1_unref s2_delete s1_commit
