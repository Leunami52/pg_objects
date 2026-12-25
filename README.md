# pg_objects — object identity, references and hierarchy-wide constraints for PostgreSQL

PostgreSQL calls itself an object-relational database, and its table
inheritance is the most visible object feature it has. It is also the feature
its own documentation warns against, because the constraints that make a
schema trustworthy stop at the edge of each table:

* a `UNIQUE` or `PRIMARY KEY` on a parent says nothing about its children, so
  two rows of one hierarchy can share a "unique" key;
* a `FOREIGN KEY` to a parent cannot see rows stored in a child, so you cannot
  reference "any person" if employees live in their own table;
* SQL:1999's other half of the object model — `REF` types and following a
  reference with `->` instead of a join — was never implemented at all.

`pg_objects` is an extension for stock PostgreSQL 16 to 19 that fills those three
gaps. It needs no patched server and keeps no catalog tables of its own:
everything it creates is an ordinary constraint, index, trigger, default or
function, so `pg_dump`, `pg_restore`, replication and existing tools keep
working (with a few conditions; see Limitations).

| Gap in PostgreSQL | What pg_objects adds |
|---|---|
| No identity across a hierarchy | A `ref` type and an identity column that is unique over the whole hierarchy and always names the table the row really lives in |
| No foreign keys to a hierarchy | Checked references: scope ("must be an employee or a subclass"), existence, and `ON DELETE` restrict / cascade / set null |
| No `REF` navigation | `(order.customer::person).name`, late-bound `->` and `->>`, `to_json(ref)` — executed as a single index probe, or turned into a join by the planner when that is cheaper |
| No hierarchy-wide `UNIQUE` | Hierarchy keys on any columns, usable as the target of real foreign keys |

## A short tour

`demo.sql` is a runnable version of this.

```sql
CREATE EXTENSION pg_objects;
SET search_path = public, objects;

CREATE TABLE person   (name text, email text);
CREATE TABLE employee (salary numeric) INHERITS (person);
CREATE TABLE company  (cname text);
SELECT create_class('person');      -- the whole hierarchy becomes a class hierarchy
SELECT create_class('company');
CREATE TABLE manager (reports int) INHERITS (employee);   -- joins by itself

SELECT self, name FROM person;
--     self    | name
--  person:1   | Ann
--  employee:2 | Bob
--  manager:3  | Cy

ALTER TABLE company ADD COLUMN ceo ref;
SELECT reference('company', 'ceo', 'employee');           -- any employee, managers included

SELECT name, ((employer::company).ceo::employee).name AS boss FROM person;
SELECT cname, ceo ->> 'reports' FROM company;             -- attribute of the actual subclass

UPDATE company SET ceo = 'person:1';     -- ERROR: violates check constraint "company_ceo_scope"
UPDATE company SET ceo = 'manager:999';  -- ERROR: Object manager:999 does not exist.
DELETE FROM manager WHERE name = 'Cy';   -- ERROR: Object manager:3 is still referenced from table "company".

SELECT create_key('person', 'email');    -- unique across person, employee, manager, ...
CREATE TABLE login (email text REFERENCES person_email_hkey);
```

## How it works

**Identity.** A `ref` is 12 bytes: the table the object lives in plus a 64-bit
number drawn from one sequence per hierarchy. Its text form is
`<table>:<number>`, written symbolically so that dumps survive a restore into
a database with different OIDs. `create_class` adds the identity column to the
root, and to every table of the hierarchy:

* a default that mints `make_ref('<this table>', nextval(...))`,
* an inherited `CHECK` that the stored table is the row's actual table, so a
  row cannot claim to live elsewhere, which — together with
* a per-table unique index — makes identities unique over the whole
  hierarchy. (The number may be supplied explicitly on insert; it is the
  table part that cannot be forged.)

Tables that are later created with `INHERITS`, or attached with
`ALTER TABLE ... INHERIT`, are adopted by an event trigger. A table is a class
because it carries that constraint; there is no registry that could go stale.

**References.** `reference(tbl, col, target, on_delete, checked, "deferrable", index)`
restricts a `ref` column to a class and its subclasses with a `CHECK`
constraint and, when `checked`, installs C triggers modelled on PostgreSQL's
own foreign-key triggers: the referencing side locks the target row
`FOR KEY SHARE`; every table of the target hierarchy guards `DELETE`,
identity `UPDATE`, `TRUNCATE` and `DROP TABLE`. Row operations take the same
row locks and use the same cross-check snapshots under `REPEATABLE READ` and
`SERIALIZABLE` as built-in foreign keys, declaring a reference locks both
sides as `ADD FOREIGN KEY` does, and the isolation tests verify that
concurrent sessions cannot produce a dangling reference. As with foreign
keys, referencing a class you do not own takes the `REFERENCES` privilege,
and changes made by `BEFORE` triggers are checked too.

**Navigation.** Because a `ref` names the table, dereferencing reads one
table through one index, however many tables the hierarchy has — whereas
a join against the hierarchy root must visit every child's index. Each class
gets a cast, so `(r::person).name` works and returns `NULL` for a null or
dangling reference. As when querying an inheritance parent, the right to
`SELECT` from the class named in the cast covers its subclasses; the
late-bound forms need it on the table the object is actually in. Three
things make this fast:

* the probe keeps its index scan open between rows of a query (released at
  end of statement, on error, and before DDL);
* a planner hook rewrites a dereference into `LEFT JOIN class ON class.self = r`,
  plans the query both ways and keeps the cheaper plan, so bulk queries get
  hash joins and selective ones keep the probe
  (`SET pg_objects.deref_join = off | auto | on`);
* `->`, `->>` and `to_json` resolve attributes against the row's actual class
  at run time.

**Hierarchy keys.** `create_key(tbl, cols...)` creates a registry table with a
real primary key over the key columns, and triggers on every table of the
hierarchy that keep it in step (including `TRUNCATE`, and tables added
later). Uniqueness is therefore decided by an ordinary unique index, with
the concurrency behaviour of one, and because the registry is a plain table,
real foreign keys can point at it.

## API

All objects live in schema `objects`.

| | |
|---|---|
| `create_class(tbl, col DEFAULT 'self')` | Make the hierarchy rooted at `tbl` a class hierarchy |
| `reference(tbl, col, target, on_delete DEFAULT 'restrict', checked DEFAULT true, "deferrable" DEFAULT false, index DEFAULT true)` | Declare a reference column; `unreference(tbl, col)` undoes it |
| `create_key(tbl, VARIADIC cols)`, `drop_key(...)`, `key_registry(...)` | Hierarchy-wide unique keys |
| `r::class`, `deref(r, NULL::class)` | The referenced row, as `class` |
| `r -> 'col'`, `r ->> 'col'`, `to_json(r)` | Late-bound access: follow a reference attribute, read any attribute as text, the whole object |
| `ref_exists(r)`, `ref_class(r)`, `ref_id(r)`, `is_of(r, class)`, `make_ref(class, id)` | Inspecting and building references |
| `subclasses(class)`, `superclasses(class)` | The hierarchy |
| views `classes`, `reference_columns` | What is declared in this database |
| `=`, `<`, ..., btree and hash operator classes, `min`, `max` | `ref` sorts, indexes, hashes and groups like any scalar |

## Results

Measured by `bench/bench.py` on an optimised build; the full tables are in
`bench/RESULTS.md`.

1,000,000 objects, 1,000,000 referencing rows, hierarchies of 1 to 64 tables.
"Conventional" is the best you can do today: a `bigint` key indexed in every
table, joined against the hierarchy root.

| | 1 table | 4 tables | 16 tables | 64 tables |
|---|---:|---:|---:|---:|
| Follow one reference, queries/s: conventional | 117,537 | 90,805 | 27,872 | 12,868 |
| Follow one reference, queries/s: pg_objects | 125,461 | 116,320 | 121,535 | 117,454 |
| Follow 1% of references, ms: conventional | 35.6 | 43.3 | 43.3 | 42.2 |
| Follow 1% of references, ms: pg_objects | 8.0 | 8.9 | 13.2 | 14.6 |
| Follow every reference, ms: conventional | 188 | 167 | 160 | 156 |
| Follow every reference, ms: pg_objects (planner picks the join) | 186 | 190 | 173 | 169 |
| Follow every reference, ms: pg_objects with the rewrite off | 880 | 960 | 1,387 | 1,531 |

* Point navigation does not slow down as the hierarchy grows; the
  conventional join does, and is 9.1x slower at 64 tables.
* Selective navigation is 2.9x to 4.9x faster.
* Bulk navigation is between 1% faster and 14% slower than a hand-written
  join (worst at 4 tables), and only that close because of the planner
  rewrite: probing row by row is 4.7x to 9.1x slower than the join.
* Checked references cost about what built-in foreign keys cost where those
  are possible at all (inserting 200,000 referencing rows: 606 ms against
  575 ms; deleting 20,000 objects: 104 ms against 135 ms), and work for a
  16-table hierarchy (629 ms), where a foreign key cannot be declared.
* A hierarchy key makes inserts 2.8x as expensive as a per-table `UNIQUE`
  constraint, which does not give hierarchy-wide uniqueness (200,000 rows:
  1,147 ms against 408 ms; 53 ms with no key at all).
* A `ref` index is 41% larger than a `bigint` index (30.1 MB against 21.4 MB
  per million rows).

These are single-machine, single-client, warm-cache numbers.

## Verification

The figures are for version 1.1.0 and PostgreSQL 16.16, 17.12, 18.7 and 19.0,
all built with assertions. What is marked † ran on the release but for one
line: a check, added last, that makes `replan_dereferences()` refuse to run
on a standby.

| | 16 | 17 | 18 | 19 |
|---|---|---|---|---|
| Regression (9) and isolation (7) suites | pass | pass | pass | pass |
| Dump and restore, logical replication, hot standby | pass | pass | pass | pass |
| Upgrade from 1.0 | pass | pass | pass | pass |
| `pg_upgrade` to 18 and to 19 | pass | pass | pass | – |
| Schema fuzzing, rounds passed | 599 of 600 | 598 of 600 | 400 of 400 | 400 of 400 |
| the same † | 399 of 400 | 398 of 400 | 2400 of 2400 | 800 of 800 |
| Key fuzzing, rounds passed | 800 of 800 † | 800 of 800 † | 1200 of 1200 | 2400 of 2400 † |
| Suites with caches discarded † | – | – | pass (72 min) | pass (67 min) |
| Soak † | – | – | – | pass |

* **Regression and concurrency suites.** `make installcheck` runs nine
  regression suites and seven isolation suites with 44 interleavings of
  concurrent sessions. The planner suite runs its queries with the rewrite
  forced off and forced on and requires identical results.
* **Cache-discard run.** `test/discard.sh` runs the regression suites with
  `debug_discard_caches=1` (every catalog cache entry thrown away at every
  opportunity), which exposes pointers kept across an invalidation. The
  isolation suites are not run in this mode.
* **Dump, replication, upgrade.** `test/dump_restore.sh plain|custom`
  round-trips a database using every feature and checks that the copy is
  identical and still enforces everything. `test/logical.sh` replicates
  inserts, updates and deletes of class tables between two servers.
  `test/standby.sh` reads through references on a hot standby with the
  rewrite off and on, checks that functions that write are refused there, and
  promotes it. `test/upgrade.sh` upgrades a database from version 1.0, with
  damaged key registries among others, and requires the result to be
  identical to a new installation. `test/pg_upgrade.sh OLD_BINDIR NEW_BINDIR`
  moves a database to a newer major version.
* **Fuzzing.** `test/fuzz/fuzz.py` drives four concurrent sessions with
  random data changes, schema changes, ownership and privilege changes and
  hand-made damage to the extension's own triggers and constraints, then
  checks six invariants (identity, scopes, no dangling checked reference,
  key registries equal to the hierarchies, triggers complete), dumps,
  restores and checks again. Any internal error raised under extension code
  fails the round. The six rounds that did not pass on 16 and 17
  prove nothing either way: PostgreSQL could not restore a dump of the tables they had
  generated (conflicting inherited defaults; before 18, a column that is
  nullable only in the child table), which happens without the extension
  too. 20 rounds of malformed input passed on each version.
  In developing 1.1.0 the fuzzer found that dangling references could be
  accepted (see the changelog), an error in a schema change under
  concurrency, and one in planning while a class was being dropped; all are
  fixed and the figures above are from after that.
  `test/fuzz/keys.py` compares key registries with their tables after every
  statement while random user triggers change the same rows again: about
  112,000 comparisons without a difference.
* **Joined against not joined.** 32,000 random queries on 19 † gave the same
  results with the planner rewrite off, on and left to choose, under four
  planner configurations; 27 ran into the time limit. An earlier build did
  the same 32,000 with other seeds, and 3,000 with PostgreSQL 19's
  `test_plan_advice` module. The generator is not part of this repository.
* **Soak.** 30-minute runs on 19 with four long-lived sessions. With a steady
  schema, session memory rose from 6.8 to 7.8 MB in the first half and stayed
  there. With constant schema churn, memory outside PostgreSQL's compiled
  functions and plans went from about 4 MB to between 5.2 and 7.2 MB, in
  steps as PostgreSQL's catalog cache doubled; total memory reached 80 to
  90 MB, because PostgreSQL keeps every compiled version of a trigger
  function for the life of a session. That growth is PostgreSQL's, not the
  extension's, but it is real: sessions that see thousands of key creations
  should reconnect now and then.
* **Review.** The reviewers are AI models; they read the code. For 1.1.0 six
  went through all of it, each for one subject (PostgreSQL 19,
  concurrency, memory, planner, security, semantics); the fixes went through
  four more rounds. Findings were fixed or are listed under Limitations. The
  last round's two were fixed and tested but not reviewed again.
* **Not covered.** No fuzzing of logical replication or of foreign tables (the
  fix that refuses them has no regression case: no writable foreign-data
  wrapper was installed). No cache-discard run and no soak on 16 and 17. The
  benchmarks above are of 1.0.0 on PostgreSQL 18; a shorter run on the same
  machine showed no difference between 1.0.0 and 1.1.0.

## Limitations

These are known and deliberate.

**Not supported (refused with an error)**

* Classes are ordinary permanent tables. Temporary and unlogged tables
  cannot be classes (they lose their rows without any trigger firing),
  foreign tables cannot inherit from a class, partitioned tables cannot hold
  reference columns, and temporary tables cannot hold checked references.
* A class table cannot be taken out of its hierarchy with
  `ALTER TABLE ... NO INHERIT`.
* A subclass whose objects are still referenced cannot be dropped, unless
  the reference's `ON DELETE` action says what to do or the referencing
  table is dropped with it. Dropping the class a reference is scoped to
  needs `CASCADE`, which removes the scope the way it would remove a foreign
  key: the references are left dangling and the column stays checked for
  new values only. The same goes for a reference column whose scope
  constraint its owner has dropped by hand.
* Dereferencing into a table with row-level security raises an error rather
  than bypass a policy.
* The constraints that carry identities and scopes cannot be made
  `NOT ENFORCED` (possible since PostgreSQL 19), nor the identity column
  nullable, and a table cannot inherit from two classes whose identity
  columns have different names.
* While a column is part of a hierarchy key it cannot be dropped, change its
  type or, if generated, its expression: these rewrite values without firing
  a trigger. Drop the key first. (Dropping the column a generated key column
  is computed from, or the key column's type, with `CASCADE` is not caught;
  writes to the table fail afterwards.) The expression of a generated column
  that is a checked reference cannot be changed either. Virtual generated columns cannot be part of
  a key; keyed tables and key registries cannot be made unlogged.
* A hierarchy that has been a class before and lost its identity column
  cannot be made a class again while a reference column is still scoped to
  it: identities would start anew, and old references would name new objects.

**Behaviour to know about**

* The event triggers that adopt new subclasses and guard dropped ones are
  created by the first `create_class()` or `create_key()` in a database,
  which therefore takes a superuser. A partial dump (`pg_dump -n` / `-t`)
  does not carry them: run `SELECT objects.install_event_trigger()` in the
  restored database. After any restore, the first `CREATE` or `ALTER TABLE`
  re-links each class's cast to its table; before that, dropping a class
  needs `CASCADE`. `SELECT objects.rebind_casts()` does the same at once.
* Enforcement of a reference into someone else's class lasts as long as the
  `REFERENCES` privilege does (a built-in foreign key would keep enforcing).
  While the referencing table's owner lacks it - after a `REVOKE`, a change
  of either table's owner, or a lost role membership - deleting or
  truncating the target neither is held up by that reference nor cascades
  or sets it to null, so it can dangle. Nothing re-validates the column when
  the privilege comes back. Tables of one owner are never affected. When a
  class table is dropped, only the privilege on the class the column is
  scoped to counts, not one granted on the dropped subclass alone.
* One declaration per column and table: to change a reference's action,
  target or checking (also from unchecked to checked), call `unreference()`
  and then `reference()` again. Where a table gets the same column from
  several declarations (its own and its parents'), the stricter setting
  holds in each respect: `restrict` before `set null` before `cascade`, not
  deferrable before deferrable. `reference()` raises a notice when that
  overrides what was asked for.
* A declaration cannot be changed in a transaction that still has deferred
  checks pending on the tables concerned.
* `unreference()` on a table removes the check from every table below it as
  well, including a child that had been given a declaration of its own
  before the parent got one (that child keeps its scope constraint; call
  `reference()` on it again). Tables that inherit the column from another
  checked parent stay checked.
  Declaring a reference on a table that already has rows also needs `SELECT`
  on the target tables, to validate them.
* References support `ON DELETE` actions only. An object's identity cannot be
  updated while it is referenced, and there is no `ON UPDATE CASCADE`.
* A reference into a table that has since been dropped (possible for
  unchecked references, and after `DROP ... CASCADE` of a referenced class)
  is written `0:<id>`. It still satisfies its column's scope, is never equal
  to a live reference, and after a dump and restore two such references with
  the same number are equal even if they pointed into different tables, so
  a unique index over such a column can fail to restore. The stored value
  keeps the dropped table's OID; should PostgreSQL ever assign that OID to
  a new table (after OID wraparound), the reference would read as pointing
  into that table, so clean up dangling references rather than keep them.
  Tables are always
  written by name; neither the text form nor `make_ref()` accepts a numeric
  table OID that names no table. A key left behind in a key registry by a
  dropped table (see below) still shows that table's OID in `holder`.
* `TRUNCATE` of a table that has a hierarchy key is refused in
  `REPEATABLE READ` and `SERIALIZABLE` transactions, and a data change there
  fails with a serialization error (retry the transaction) if, after the
  transaction's snapshot, the key was created or re-created, or the table
  was created in or joined the keyed hierarchy.
* `unreference()` works on the table where the reference was declared. On
  a table that inherits the column from a table where it is checked it is
  refused, and tables that inherit the column along a second line stay
  checked.
* `ON DELETE CASCADE` and `SET NULL` are carried out at the end of the
  deleting statement even under `SET CONSTRAINTS ... DEFERRED`; only the
  check that nothing restricts the delete can be deferred. This matches
  foreign keys. If the trigger that carries them out
  (`objects_ref_guard_act`) is disabled on a class table, or would not fire
  under the session's `session_replication_role`, deleting a referenced
  object from it is refused. Enable or disable the extension's triggers of a
  table together; with only some of them set to `ENABLE ALWAYS`, changing
  `session_replication_role` before a deferred check has run can defeat it.
* Schema changes that involve classes, references or hierarchy keys
  (including `CREATE`/`ALTER`/`DROP TABLE` on such tables, and
  `ALTER SCHEMA` in a database that uses the extension) are refused in
  `REPEATABLE READ` and `SERIALIZABLE` transactions, whose snapshot may
  predate schema changes by other sessions. Data changes and queries are not
  affected. With `default_transaction_isolation` set to one of these levels
  this includes `pg_restore`, with or without `--clean`, and every migration
  script: set `READ COMMITTED` for such sessions.
* `GRANT` and `REVOKE` on a table take no lock on it, so in PostgreSQL an
  `ALTER TABLE` on the same table at the same moment can fail with the
  internal error "tuple concurrently updated". The extension's functions
  issue `ALTER TABLE` and can fail the same way; nothing is changed, and the
  call can be repeated.
* A session's memory grows by roughly 100 kB each time it first changes data
  in a table of a keyed hierarchy after that key or table was created anew,
  because PostgreSQL keeps the compiled form of a trigger function for every
  table and function version it has run, dropped ones included. Schemas that
  create and drop keys or keyed tables continuously should recycle their
  connections; with a stable schema memory stays flat.
* Dropping a non-empty table of a keyed hierarchy while a *deferred* foreign
  key points at the key registry fails; run `SET CONSTRAINTS ALL IMMEDIATE`
  first.
* When a table of a keyed hierarchy is dropped by a role that could not
  write to the key registry, its keys stay behind until the value is next
  used, when they are replaced. They are not replaced if that table's OID
  names a relation again (a table, index, sequence or the like): after an
  OID wraparound, or after a dump and restore, where such a key is restored
  with the bare number, which may be any relation's in the new database; delete such rows from the registry by hand before
  dumping. Registries are recognised by name and
  comment, so a look-alike table (with a failing or blocking `DELETE`
  trigger) can make a superuser's `DROP` of a keyed table fail; its trigger
  runs with its own owner's rights only.
* Renaming a key column, a key registry or the schema a registry lives in is
  not followed by the key's trigger function, and writes to the hierarchy
  then fail: drop the key first and create it again afterwards. Renaming or
  moving the tables of a keyed hierarchy is harmless; the registry keeps its
  name. Renaming a class or its schema is followed by its cast.
* An `AFTER` trigger of your own that changes the key of the row that fired
  it, or deletes that row, must fire after the key's trigger if the statement
  also changed the key: give it a name that sorts after `objects_hkey_...`,
  or use a `BEFORE` trigger. Otherwise the statement is refused, and so is
  one whose `RETURNING` list calls a function that does such a thing. The
  same goes for an `AFTER TRUNCATE` trigger that fills the table again
  (`objects_hkeyt_...`), and one that fills another table truncated by the
  same command is refused whatever its name.
* A row whose key is missing from the registry, because it was written while
  the key's trigger was disabled or under
  `session_replication_role = replica`, cannot have its key changed or be
  deleted until `objects.register_holder(registry, tbl)` has been run. (1.0
  let this pass, which is how a registry could go wrong for good.)
* `ON DELETE CASCADE` and `SET NULL` verify that no reference remains. If a
  `BEFORE` trigger on the referencing table prevents the action, the delete
  fails, where a foreign key would leave a dangling row behind.
* The owner of a class can disable the guard triggers or drop the identity
  constraint by hand, as a superuser can disable foreign-key triggers.
* What the extension creates is meant to be left as it is. It copes with
  much of what can be done to these objects by hand (a dropped cast comes back with the next `ALTER TABLE`, and so does a
  key trigger dropped from a table below the root of its hierarchy, though
  with rows in the table only if table and key have the same owner; a scope constraint dropped
  with `ALTER TABLE ... DROP CONSTRAINT`, or along with its class by
  `DROP TABLE ... CASCADE`, leaves the column's checks in
  place on the tables that had them, still enforced there against any
  class, until the next `reference()` or `unreference()` removes them;
  tables created below afterwards are not checked), but
  not with all of it:
  * a renamed guard trigger is no longer recognised when its table is
    dropped, so references to the dropped table's objects are not followed
    up; a trigger of another function under a guard trigger's name makes
    `reference()` fail until it is renamed;
  * a check trigger that is disabled on a table still counts as present
    when the table joins a checked reference with `ALTER TABLE ... INHERIT`,
    so the rows it brings along are not validated;
  * a renamed key trigger or key trigger function is no longer recognised,
    and tables created below it afterwards are outside the key;
  * the unique index on a class's identity column, if dropped, makes
    dereferences into that table fail (or, planned as a join, return a row
    for every duplicate identity);
  * the function behind a class's cast goes to the new owner when the table
    is given to another role; if somebody has changed the function, the
    change of owner is refused until it is dropped;
  * schema changes made while the event triggers are disabled, or under
    `session_replication_role = replica`, are not followed. Afterwards run
    `objects.adopt(tbl)` on new subclasses and `objects.inherit_triggers(tbl)`
    on every new child of a table with references or keys, parents first;
  * a table that declared a scope of its own for a column it also inherits
    keeps its checks when the parent's scope is dropped by hand (or goes
    with `DROP TABLE ... CASCADE` of the class it named); they then apply to
    the table's own scope, whose classes may have no guard triggers: use
    `unreference()` on the parent instead.
* Only ordinary, permanent tables can be part of a keyed hierarchy or hold
  checked references; a temporary, unlogged (keys) or foreign table cannot
  be created below one. `create_key()` takes the owner of the table. A
  table that has rows can join a keyed hierarchy (`ALTER TABLE ... INHERIT`)
  only if it has the same owner as the key (its keys are then entered as
  that owner, whoever runs the command); a table of another owner that lost its key trigger
  keeps its old keys in the registry when the trigger is restored, and
  they raise unique violations until the registry's owner deletes them
  (for a table of the registry's own owner,
  `objects.register_holder(registry, table)` brings the registry up to
  date); a role granted
  `TRIGGER` on a keyed table can attach a look-alike key of its own there,
  which new children then inherit; a table below two hierarchies
  whose keys carry the same name is refused. When a table comes
  under a checked reference (a new child of the referencing table, or one
  joining it), the referenced class is locked against all writes until the
  transaction ends, as when a foreign key is added; this takes the
  `REFERENCES` privilege there. Rows it brings along are checked then, which
  takes `SELECT` on the tables they point into, as `reference()` does. Where row-level security would hide a
  table's rows from the role running `reference()`, `create_key()` or such an
  `ALTER TABLE`, the operation is refused. Where the extension writes a key registry itself
  (dropping a table of a keyed hierarchy, a table joining one), it does so
  as the registry's owner in a restricted context, in which PostgreSQL
  refuses deferred triggers: a foreign key to a registry may be
  `DEFERRABLE`, but while it is in deferred mode such a `DROP TABLE` or
  `ALTER TABLE` fails until `SET CONSTRAINTS ALL IMMEDIATE` is run in the
  transaction; `INITIALLY DEFERRED` foreign keys to a registry are best
  avoided. A key that was changed while its table had lost the key trigger
  is, when the trigger is restored, removed and entered anew: foreign keys
  on the registry see a delete (`ON DELETE`), not an update. Key registries are recognised by
  their comment: do not dump with `--no-comments`.
* A deferred guard is stricter than a deferred foreign key: deleting a
  referenced object and inserting one with the same identity again in the
  same transaction still fails at commit.
* Every role that uses classes needs `USAGE` on schema `objects` (granted
  to `PUBLIC` at installation); without it queries and deletes fail with a
  permission error.
* A registry whose hierarchy is gone is removed by the `DROP TABLE` that
  removed the last of it, or the one that removed the last foreign key
  pointing at it, if the dropping role may; otherwise
  `SELECT objects.cleanup_keys()` removes all such registries. One that a
  view or other object still depends on is left alone.
* A dereference inside a view is checked against the caller's privileges,
  not the view owner's.
* The planner rewrite needs the library to be loaded. It loads on the first
  use of any `pg_objects` function in a session; set
  `session_preload_libraries = 'pg_objects'` to have it from the first query.
  The rewrite is skipped for `FOR UPDATE`, set operations, grouping sets,
  cursors declared in SQL or PL/pgSQL (one that a client opens through the
  protocol may be planned as a join, and is then not usable with
  `WHERE CURRENT OF`), and classes the user may not read at table level, which fall back
  to the probe; also for reference expressions that are volatile or could
  fail (a cast from `text`, say), and for queries over a sorted subquery, a
  function or a `VALUES` list, whose order a join might not keep, unless the
  query sorts its own result. A query that dereferences is planned twice.
  With `pg_plan_advice` (PostgreSQL 19), advice is given for whichever of the
  two plans is being made; feedback about advice that did not match can stem
  from the plan that was not chosen.
* PostgreSQL 19's `pg_plan_advice` sees a joined class as a table of that
  name, and its advice works for it. With `deref_join = auto` a query is
  planned with and without the joins, so that
  `pg_plan_advice.feedback_warnings` can report advice as not matched that
  the chosen plan does follow; with `on` it does not.
* A cached query (a prepared statement, or one in a PL/pgSQL function) that
  dereferences a class is analyzed again after `ALTER TABLE` on that class.
  The event trigger sees to that; with event triggers disabled, such a query
  can go on reading the column that used to have the name.
* A class that a cursor dereferences is locked from the first `FETCH` that
  needs it, not from `DECLARE CURSOR` on, as a joined table would be.
* The join form locks all tables of the hierarchy (`ACCESS SHARE`), as any
  query on the class does, and reads them in one snapshot. A dereference in
  a `VOLATILE` function sees what its statement sees.
* An object dereferenced as a superclass shows the superclass's expression
  for a *virtual* generated column, as a query on the superclass does; `->>`
  and `to_json` show that of the object's own class.

**Replication, restore, maintenance**

* Logical replication: publish the tables of a hierarchy individually and
  give each a primary key on, or `REPLICA IDENTITY USING INDEX` of, its
  identity column's unique index (`<table>_self_key`) if rows are updated or
  deleted. References travel by table name, so the subscriber needs tables of
  the same names; do not use the `binary` option, which sends the publisher's
  table OIDs, in references and in key registries. The apply worker fires no
  ordinary triggers: checks and guards do not run on the subscriber, and a key
  registry there stays empty. That is right for a subscriber that is only
  read; before writing to it, or after a switch-over, run
  `objects.register_holder(registry, tbl)` for each keyed table.
* On a hot standby everything can be read, by either form of dereference. The
  functions that change something are refused there.
* `pg_dump --data-only` output restores into an existing schema only with
  `--disable-triggers`, as with circular foreign keys; the key registries are
  dumped with their contents.
* `TRUNCATE ... RESTART IDENTITY` on a class, and `setval()` on its sequence,
  make it issue numbers a second time. Checked references are safe, since
  their targets cannot be truncated away; an unchecked reference left over
  from before would come to name a new object.
* `REPACK`, `VACUUM FULL` and `CLUSTER` keep identities and references.
  `REPACK (CONCURRENTLY)` of PostgreSQL 19 needs a primary key or
  `REPLICA IDENTITY USING INDEX <table>_self_key`, and like every use of that
  command is not MVCC-safe: a transaction with an older snapshot can find the
  table empty, and references into it dangling, until it ends.

**Costs**

* A hierarchy key costs one extra index insertion and a trigger call per
  row, and a trigger call for every update of a table in the hierarchy.
* A `ref` is 4 bytes larger than a `bigint` key.
* The identity column is added at the end of the root table, which matters
  only for `INSERT` without a column list.

## Building and running

Requires PostgreSQL 16, 17, 18 or 19 with development headers (`pg_config` on
the `PATH`). Most testing happened on 18 and 19; see Verification for what
was run on which. On 16 and 17 the planner leaves
dereferences in grouped queries (`GROUP BY`) as row-by-row probes instead of
considering a join.

```sh
make && make install         # PG_CONFIG=/path/to/pg_config picks the server
make installcheck            # needs a running server
test/dump_restore.sh
test/upgrade.sh              # writes to the server's extension directory
test/logical.sh              # starts two servers of its own
test/standby.sh              # likewise
psql -f demo.sql
```

To upgrade from 1.0, install the new version, then in a **new session** as a
superuser, in each database: `ALTER EXTENSION pg_objects UPDATE;` and read
the warnings, if any. See the changelog for what to check afterwards.

The other tools use `pg_config`, `psql` and `pgbench` from the `PATH` and
the server named by the usual `PG*` environment variables, connecting as a
superuser:

* `./build.sh` does a clean build and install.
* `test/discard.sh` runs the regression suites with cache discarding forced
  on (about an hour; needs a server built with assertions).
* `python3 test/fuzz/fuzz.py ddl --seeds 1-20` runs the fuzzer; set
  `FUZZ_SERVER_LOG` to the server's log file, and on PostgreSQL 19
  `FUZZ_PG_DUMP` to a `pg_dump` built without assertions. Use a throwaway server: the
  fuzzer creates and drops databases and a role, and changes
  `backtrace_functions`.
* `python3 test/fuzz/keys.py --seeds 1-8` runs random user triggers against
  hierarchy keys and compares registry and tables after every statement.
* `python3 bench/bench.py [--quick]` reproduces the measurements; use a
  server built without assertions.

(`./build.sh debug|rel` and some defaults in these tools refer to a private
toolchain of the development workspace and are of no use outside it.)

## Layout

```
pg_objects--1.1.sql   SQL API: type, operators, class/reference/key management
pg_objects--1.0--1.1.sql   upgrade from version 1.0
src/ref.c             the ref type
src/classinfo.c       cached class and inheritance information
src/deref.c           dereferencing and the scan cache
src/ri.c              checked-reference triggers
src/rewrite.c         planner hook: dereference -> join
src/util.c            helpers for the SQL functions and event triggers
test/                 regression, isolation, dump/restore, upgrade, replication and standby tests
demo.sql              the tour above
bench/                benchmark driver and results
CHANGELOG.md          what each release contains
```

## License

Released under the PostgreSQL License; see `LICENSE`.
