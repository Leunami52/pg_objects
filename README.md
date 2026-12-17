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

`pg_objects` is an extension for stock PostgreSQL 16, 17 and 18 that fills those three
gaps. It needs no patched server and keeps no catalog tables of its own:
everything it creates is an ordinary constraint, index, trigger, default or
function, so `pg_dump`, `pg_restore`, replication and existing tools keep
working.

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

**Navigation.** Because a `ref` names the table, dereferencing is one index
probe into exactly one table, however many tables the hierarchy has — whereas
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

All figures are for PostgreSQL 18.7 built with assertions, unless a line
says otherwise. The suites, dump and restore and a short fuzz campaign ran
on the released code; the long runs (cache-discard, the large fuzz campaign,
soak) ran on the code just before the last review round's four small
changes, which the suites cover.

* **Regression and concurrency suites.** `make installcheck` runs seven
  regression suites (identity, dereferencing, references, hierarchy keys,
  scan-cache lifetime, planner rewrite, and the cases found in review and
  fuzzing) and six isolation suites with 41 interleavings of concurrent
  sessions. All pass. The planner suite runs 25 query shapes with the
  rewrite forced off and forced on and requires identical results.
* **Cache-discard run.** `test/discard.sh` runs the seven regression suites
  with `debug_discard_caches=1` (every catalog cache entry thrown away at
  every opportunity), which exposes pointers kept across an invalidation.
  All seven pass (65 minutes, suites in parallel). To make that feasible the
  planner suite uses 120 rows instead of 3000 and the scan-cache suite 50
  repetitions; the isolation suites are not run in this mode.
* **Dump and restore.** `test/dump_restore.sh plain|custom` round-trips a
  database using every feature and checks that the copy is identical and
  still enforces everything. Both pass.
* **Fuzzing.** `test/fuzz/fuzz.py` drives four concurrent sessions with
  random data changes, schema changes, ownership and privilege changes and
  hand-made damage to the extension's own triggers and constraints, then
  checks six invariants (identity, scopes, no dangling checked reference,
  key registries equal to the hierarchies, triggers complete), dumps,
  restores and checks again. Any internal error raised under extension code
  fails the round. The last full campaign ran 1200 schema rounds in eight
  parallel streams and 20 input rounds, without a crash: 1199 schema rounds
  passed and one found a real defect. A session that had rolled back a
  `DROP TABLE` of one subclass could go on believing that its sibling
  subclasses were outside the hierarchy, so that a `TRUNCATE` or a delete in
  that session left references to their objects dangling. The cause was a
  cache of inheritance trees that was discarded too selectively; it is now
  discarded on every change PostgreSQL announces, and the case has a
  regression test. After the fix the failing round passed 40 times out of
  40 and a fresh campaign of the same size ran: 1199 schema rounds passed
  and one was inconclusive because PostgreSQL cannot restore one generated
  schema shape (conflicting inherited defaults); no crash.
  On the released code a short campaign of 400 schema rounds in eight
  streams passed without exception.
  Earlier campaigns (several thousand rounds) found one memory-safety defect, one
  server crash and more than a dozen integrity defects, most of them needing
  concurrent schema changes or a transaction with an old snapshot; all are
  fixed and have regression cases. The crash was in code written the same
  day and was found only by the parallel campaign.
* **Soak.** 30-minute runs with four long-lived sessions, done three times.
  With a steady schema, session memory rose by 1 MB in the first half and
  stayed there (5.5 to 6.5 MB in the last run). With constant schema churn,
  memory outside PostgreSQL's compiled functions and plans went from about
  4 MB to between 5.8 and 8.8 MB, in steps as PostgreSQL's catalog cache
  doubled; total memory reached 114 to 130 MB, because PostgreSQL keeps every
  compiled version of a trigger function for the life of a session. That
  growth is PostgreSQL's, not the extension's, but it is real: sessions that
  see thousands of key creations should reconnect now and then.
* **Review.** Fifteen review rounds by a second model, two of them reading
  the whole code to predict defects before fuzzing. Findings were fixed or
  are listed under Limitations. The last round examined the cache fix above
  and judged it complete; the four small changes it asked for (a clearer
  error context, a refusal of key registries whose primary key was made
  deferrable, one more cache invalidation, `ONLY` in one statement) are
  covered by the suites and the short campaign but have had no review of
  their own. The reviewer reads the code; it does not compile or run it.
* **PostgreSQL 16 and 17** (16.16 and 17.12, built with assertions). All
  suites and both dump-and-restore variants pass. Fuzzing: 10 input rounds
  and 510 schema rounds on each, the last 60 on the released code, with no
  failure attributable to the extension. Two rounds reported internal
  errors of PostgreSQL's own: `GRANT` racing a `DROP TABLE` on 17, and
  `GRANT` racing an `ALTER TABLE` on 16 ("tuple concurrently updated",
  reproduced on PostgreSQL 16 without the extension).
  No cache-discard run and no soak on these versions.
* **Not covered.** No fuzzing of logical replication or of foreign tables (the fix that refuses them has no
  regression case: no writable foreign-data wrapper was installed). The
  benchmarks were run on PostgreSQL 18 only.
* Logical replication of class tables (insert, update, delete; binary mode)
  was checked by hand. Updates and deletes need
  `ALTER TABLE t REPLICA IDENTITY USING INDEX t_self_key`.

## Limitations

These are known and deliberate.

**Not supported (refused with an error)**

* Classes are ordinary permanent tables. Temporary and unlogged tables
  cannot be classes (they lose their rows without any trigger firing),
  foreign tables cannot inherit from a class, partitioned tables cannot hold
  reference columns, and temporary tables cannot hold checked references.
* A class table cannot be taken out of its hierarchy with
  `ALTER TABLE ... NO INHERIT`. The combined form `NO INHERIT a, INHERIT b`
  is caught only in sessions that have the library loaded, one more reason
  to preload it (see below).
* A subclass whose objects are still referenced cannot be dropped, unless
  the reference's `ON DELETE` action says what to do or the referencing
  table is dropped with it. Dropping the class a reference is scoped to
  needs `CASCADE`, which removes the scope the way it would remove a foreign
  key: the references are left dangling and the column stays checked for
  new values only. The same goes for a reference column whose scope
  constraint its owner has dropped by hand.
* Dereferencing into a table with row-level security raises an error rather
  than bypass a policy.

**Behaviour to know about**

* The event triggers that adopt new subclasses and guard dropped ones are
  created by the first `create_class()` or `create_key()` in a database,
  which therefore takes a superuser. A partial dump (`pg_dump -n` / `-t`)
  does not carry them: run `SELECT objects.install_event_trigger()` in the
  restored database. After any restore, the first `CREATE` or `ALTER TABLE`
  re-links each class's cast to its table; before that, dropping a class
  needs `CASCADE`.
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
  was created in or joined the keyed hierarchy. The same error is raised
  there for a row whose key is missing from the registry because it was
  written while the key's trigger was disabled.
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
  object from it is refused.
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
* Hierarchy keys are found by name. Renaming a key column, the root table
  of a keyed hierarchy, or the schema it lives in, is not followed: drop the
  key first and create it again afterwards. Renaming a class or its schema is followed by its cast.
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
  * a class's cast function keeps its owner when the table is given to
    another role, and then follows renames only when a superuser or the
    old owner next runs `CREATE TABLE` or `ALTER TABLE`;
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
  whose keys carry the same name is refused. A table that comes
  under a checked reference (a new child of the referencing table, or one
  joining it) and brings rows with references along locks the referenced
  class against all writes until its transaction ends, which takes the
  `REFERENCES` privilege there; the rows are checked then, which takes `SELECT` on the tables they
  point into, as `reference()` does. Where row-level security would hide a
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
  their comment: do not dump with `--no-comments`. Changing the type of a key column or
  dropping it is not supported: drop the key first.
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
  volatile reference expressions, and classes the user may not read at table
  level, which fall back to the probe. A query that dereferences is planned
  twice.

**Costs**

* A hierarchy key costs one extra index insertion and a trigger call per
  row, and a trigger call for every update of a table in the hierarchy.
* A `ref` is 4 bytes larger than a `bigint` key.
* The identity column is added at the end of the root table, which matters
  only for `INSERT` without a column list.

## Building and running

Requires PostgreSQL 16, 17 or 18 with development headers (`pg_config` on
the `PATH`). Development and nearly all testing happened on 18; see
Verification for what was run on 16 and 17. On 16 and 17 the planner leaves
dereferences in grouped queries (`GROUP BY`) as row-by-row probes instead of
considering a join.

```sh
make && make install         # PG_CONFIG=/path/to/pg_config picks the server
make installcheck            # needs a running server
test/dump_restore.sh
psql -f demo.sql
```

The other tools use `pg_config`, `psql` and `pgbench` from the `PATH` and
the server named by the usual `PG*` environment variables, connecting as a
superuser:

* `./build.sh` does a clean build and install.
* `test/discard.sh` runs the regression suites with cache discarding forced
  on (about an hour; needs a server built with assertions).
* `python3 test/fuzz/fuzz.py ddl --seeds 1-20` runs the fuzzer; set
  `FUZZ_SERVER_LOG` to the server's log file. Use a throwaway server: the
  fuzzer creates and drops databases and a role, and changes
  `backtrace_functions`.
* `python3 bench/bench.py [--quick]` reproduces the measurements; use a
  server built without assertions.

(`./build.sh debug|rel` and some defaults in these tools refer to a private
toolchain of the development workspace and are of no use outside it.)

## Layout

```
pg_objects--1.0.sql   SQL API: type, operators, class/reference/key management
src/ref.c             the ref type
src/classinfo.c       cached class and inheritance information
src/deref.c           dereferencing and the scan cache
src/ri.c              checked-reference triggers
src/rewrite.c         planner hook: dereference -> join
src/util.c            dependency and default helpers
test/                 regression, isolation and dump/restore tests
demo.sql              the tour above
bench/                benchmark driver and results
CHANGELOG.md          what each release contains
```

## License

Released under the PostgreSQL License; see `LICENSE`.
