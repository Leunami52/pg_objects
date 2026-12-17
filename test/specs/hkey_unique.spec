# A hierarchy key is unique across tables of the hierarchy even when the
# competing rows are inserted concurrently into different tables.

setup
{
  CREATE EXTENSION IF NOT EXISTS pg_objects;
  CREATE TABLE account (email text, label text);
  CREATE TABLE admin_account () INHERITS (account);
  CREATE TABLE guest_account () INHERITS (account);
  SELECT objects.create_key('account', 'email');
  CREATE TABLE session (email text REFERENCES account_email_hkey);
  INSERT INTO guest_account VALUES ('old@x', 'old');
}

teardown
{
  DROP TABLE session; SELECT objects.drop_key('account', 'email'); DROP TABLE account CASCADE;
}

session s1
step s1b	{ BEGIN; }
step s1ins	{ INSERT INTO admin_account VALUES ('k@x', 's1'); }
step s1upd	{ UPDATE account SET email = 'k@x' WHERE email = 'old@x'; }
step s1del	{ DELETE FROM account WHERE email = 'old@x'; }
step s1c	{ COMMIT; }
step s1r	{ ROLLBACK; }
step s1chk	{ SELECT email, count(*) FROM account GROUP BY email ORDER BY email; }

session s2
step s2b	{ BEGIN; }
step s2ins	{ INSERT INTO guest_account VALUES ('k@x', 's2'); }
step s2fk	{ INSERT INTO session VALUES ('old@x'); }
step s2c	{ COMMIT; }

permutation s1b s1ins s2b s2ins s1c s2c s1chk
permutation s1b s1ins s2b s2ins s1r s2c s1chk
permutation s1b s1upd s2b s2ins s1c s2c s1chk
# a foreign key into the hierarchy against a concurrent delete
permutation s1b s1del s2b s2fk s1c s2c s1chk
permutation s2b s2fk s1b s1del s2c s1c s1chk
