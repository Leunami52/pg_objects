# Changelog

## 1.1.0 — 2026-12-25

Adds PostgreSQL 19 and fixes defects found by a new review of the whole code.
**Everybody on 1.0.0 should upgrade.** Install the new files, start a new
session, and run `ALTER EXTENSION pg_objects UPDATE;` as a superuser in each
database.

Security

* A cast function that a role had put in place before a class was created was
  used if it looked right, whoever owned it. Its owner could change it later
  and have it run with the rights of anybody who followed a reference into
  the class, superusers included. Cast functions must now belong to the owner
  of the class. The upgrade hands over those still in their original state
  and warns about the others.
* A table whose cast function its owner has changed can no longer be given to
  another role with that function still in place.
* The planner rewrite did not ask for the `EXECUTE` privilege on the
  functions it replaces.
* A role with nothing but `CREATE` on a schema could make every `DROP TABLE`
  of a referenced class fail or wait, by revoking a privilege on, or locking,
  an unrelated table with a checked reference of its own. It could likewise
  hold up any superuser's `CREATE TABLE`.

Crashes and wrong results

* A cached query that read an attribute of a dereferenced object, planned as
  a join, could crash the server or return garbage after the attribute's type
  had changed or the column had been dropped. (In 1.0.0,
  `pg_objects.deref_join = off` avoids it.)
* Planning time and memory grew exponentially with the length of a path that
  cannot be planned as joins, enough to exhaust the server's memory.
* The rewrite evaluated reference expressions guarded by `CASE`, `FILTER` or
  `WHERE` for all rows, raising errors the query did not have; it could lose
  the order of a sorted subquery, break `UPDATE ... WHERE CURRENT OF`, and
  return `NULL` for a row locked after a concurrent change.
* Virtual generated columns (PostgreSQL 18) of a dereferenced object were
  `NULL`.
* A cached query went on reading a column by its position after the column had
  been replaced by another of the same name, or gave `NULL` once it was
  dropped.
* A cursor used in a savepoint that was rolled back could find objects gone;
  one that failed there kept the class "in use".
* `REVOKE` or row-level security on the class named in a cast took effect for
  a function's kept-open probe only in the next transaction.
* A whole object stored in another table could lose the value of columns added
  to its class after it was written.
* The lock on a class could be lost while its scan was still cached, after an
  error in a cursor.

Integrity

* A hierarchy key could be left with a wrong entry, and so admit duplicates,
  when a trigger that fired before the key's own, or a function in
  `RETURNING`, changed the row again; when a column was rewritten by
  `ALTER TABLE` or `ALTER TYPE ... CASCADE`; when the key was created by a
  function called from a statement that was writing the table; and when a
  table was made unlogged. All are refused now. A virtual generated column
  was accepted as a key and not enforced.
* A change to a row whose key is missing from the registry is refused now
  instead of being passed over; see below.
* `ALTER COLUMN ... SET EXPRESSION` on a generated checked reference was not
  checked. It is refused now.
* A checked reference to an object that does not exist was accepted if another
  column of the row was updated before the reference was checked. For a
  deferred check, any later `UPDATE` of the row in the same transaction did
  that; for an immediate one, a trigger of the user's own whose name sorts
  before `objects_ref_check_...`, or a function in `RETURNING`.
* A delete could overlook a reference created by a transaction that was
  committing at that moment, if it also created the table; and one whose
  declaration was changed between the two halves of a deferred check.
* `ON DELETE CASCADE` and `SET NULL` left a dangling reference if a trigger
  suppressed them. The delete fails now.
* `ALTER TABLE cls ALTER self DROP DEFAULT, NO INHERIT parent` took a class
  out of its hierarchy in sessions without the library loaded.
* Logical replication of inserts and updates into class tables failed on the
  subscriber.
* `create_class()` failed for a superuser on another role's table, and a class
  could not leave a parent that is not a class.
* `key_registry()` and `drop_key()` did not find a key after its table had
  been renamed or moved.

The update also brings the key registries in step with every table that still
has its key trigger, which locks these tables against writes until the update
commits. Where that is impossible, usually because 1.0.0 let duplicates in, a
warning names the table: resolve the cause and call
`objects.register_holder(registry, tbl)`. Until then, a row whose key 1.0.0
had lost cannot be deleted or have its key changed.

It also reads all checked references and warns of columns that refer to objects
that do not exist, with a query to find the rows. It does not change them.

Run the update in a `READ COMMITTED` transaction; it fails in others.

## 1.0.0 — 2026-12-17

First release.

* `objects.ref`: a reference type naming a row and the table it lives in;
  identity columns unique over a whole inheritance hierarchy
  (`objects.create_class`).
* Checked references (`objects.reference`): scope, existence, and
  `ON DELETE` restrict / cascade / set null across a hierarchy.
* Dereferencing: `(ref::class).column`, `->`, `->>`, `to_json(ref)`, run as
  an index probe or rewritten into a join by a planner hook.
* Hierarchy keys (`objects.create_key`): uniqueness over a hierarchy, usable
  as the target of foreign keys.
* Supports PostgreSQL 16, 17 and 18.

Known limitations are listed in the README.
