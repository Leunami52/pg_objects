# Schema changes read the catalogs through the transaction's snapshot.  Under
# REPEATABLE READ that snapshot can predate a key or class another session
# has created since, so such commands must be refused there (found by the
# fuzzer: a DROP TABLE left keys of the dropped table behind in a registry
# that was created after the dropping transaction's snapshot).

setup
{
	CREATE TABLE snap_base (code text);
	CREATE TABLE snap_kid () INHERITS (snap_base);
	CREATE TABLE snap_plain (x int);
	SELECT objects.create_class('snap_base');
	INSERT INTO snap_kid (code) VALUES ('a'), ('b');
	CREATE TABLE snap_keyed (code text);
	SELECT objects.create_key('snap_keyed', 'code');
	CREATE TABLE snap_late (code text);
	INSERT INTO snap_late (code) VALUES ('q');
}

teardown
{
	DROP TABLE IF EXISTS snap_kid, snap_late, snap_new, snap_keyed, snap_base, snap_plain, snap_other CASCADE;
}

session s1
step s1_begin	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS snapshot_taken; }
step s1_drop	{ DROP TABLE snap_kid; }
step s1_alter	{ ALTER TABLE snap_kid ADD COLUMN extra int; }
step s1_child	{ CREATE TABLE snap_other () INHERITS (snap_base); }
step s1_class	{ SELECT objects.create_class('snap_plain'); }
step s1_plain	{ ALTER TABLE snap_plain ADD COLUMN y int; CREATE TABLE snap_other (z int); DROP TABLE snap_other; }
step s1_rollback { ROLLBACK; }
step s1_keys	{ SELECT code, holder FROM snap_base_code_hkey ORDER BY 1; }
step s1_drop_rc	{ DROP TABLE snap_kid; }
step s1_delete	{ DELETE FROM snap_kid WHERE code = 'a'; }
step s1_insert	{ INSERT INTO snap_kid (code) VALUES ('c'); }
step s1_commit	{ COMMIT; }
step s1_truncate	{ TRUNCATE snap_kid; }
step s1_delete_late { DELETE FROM snap_late WHERE code = 'q'; }
step s1_keys_late { SELECT code, holder FROM snap_keyed_code_hkey ORDER BY 1; }
step s1_insert_new { INSERT INTO snap_new (code) VALUES ('x'); }
step s1_insert_keyed { INSERT INTO snap_keyed (code) VALUES ('x'); }
step s1_dups	{ SELECT code, count(*) FROM snap_keyed GROUP BY code HAVING count(*) > 1; }
step s1_update_late { UPDATE snap_late SET code = 'r' WHERE code = 'q'; }

session s2
step s2_key		{ SELECT objects.create_key('snap_base', 'code'); }
step s2_insert	{ INSERT INTO snap_kid (code) VALUES ('z'); }
step s2_rekey	{ SELECT objects.drop_key('snap_base', 'code'); SELECT objects.create_key('snap_base', 'code'); }
step s2_new		{ CREATE TABLE snap_new () INHERITS (snap_keyed); }
step s2_join	{ ALTER TABLE snap_late INHERIT snap_keyed; }

# the scenario the fuzzer found, then the same drop where it is allowed
permutation s1_begin s2_key s1_drop s1_rollback s1_keys s1_drop_rc s1_keys
# other schema changes that concern the extension
permutation s1_begin s1_alter s1_rollback
permutation s1_begin s1_child s1_rollback
permutation s1_begin s1_class s1_rollback
# ... and ones that do not
permutation s1_begin s1_plain s1_rollback
# data changes are allowed there, but must not leave a key created meanwhile
# out of step (found by the fuzzer: the delete could not see the registry's rows)
permutation s1_begin s2_key s1_delete s1_rollback s1_keys
permutation s1_begin s2_key s1_insert s1_rollback s1_keys
# TRUNCATE ignores the snapshot, but its key maintenance cannot (found by the
# fuzzer: keys inserted by another session after the snapshot stayed behind)
permutation s2_key s1_begin s2_insert s1_truncate s1_rollback s1_keys
# found in review: the key is dropped and created again, so a registry of
# that name is visible to the snapshot, but not the one in use now
permutation s2_key s1_begin s2_rekey s1_delete s1_rollback s1_keys
# found in review: a table with rows joins a keyed hierarchy after the
# snapshot; its keys are registered, but invisible to the snapshot
permutation s1_begin s2_join s1_delete_late s1_rollback s1_keys_late
permutation s1_begin s2_join s1_update_late s1_rollback s1_keys_late
# found in review: a table created after the snapshot; the transaction took
# the new table's keys for those of a dropped table and replaced them
permutation s1_begin s2_new s1_insert_new s1_insert_keyed s1_commit s1_dups
