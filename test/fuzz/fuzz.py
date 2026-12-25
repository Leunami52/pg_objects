#!/usr/bin/env python3
"""Randomised testing of pg_objects.

Needs only the Python standard library and psql.  PGHOST, PGPORT and PATH
must point at the server under test (use an assertion-enabled build), and
FUZZ_SERVER_LOG must name that server's log file, which the fuzzer reads and
a soak truncates.  The connecting role must be a superuser.

  fuzz.py input --seeds 1-20            malformed and odd values of type ref
  fuzz.py ddl   --seeds 1-200           random DDL and DML from several sessions
  fuzz.py soak  --seeds 1 --minutes 60  long, DML-heavy, many sessions

Every round is reproducible from its seed as far as the statements go (their
interleaving across sessions is not).  A round fails if

  * a statement reports an internal error (SQLSTATE class XX) or a message
    that only a bug can produce,
  * a session loses its connection or does not finish,
  * the server log shows a failed assertion, a crash or a leak warning,
  * one of the invariants in INVARIANTS does not hold afterwards, or
  * the database cannot be dumped and restored without errors, or the
    restored copy violates an invariant.

Artifacts of failed rounds are kept in the work directory (--work).
Exit status: 0 if every round passed, 1 otherwise.
"""

import argparse
import collections
import os
import random
import re
import shutil
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
# The development workspace keeps a private toolchain next to the project;
# without it FUZZ_SERVER_LOG and --work say where things are.
TOOLING = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".tooling"))
# the log of the server under test
SERVER_LOG = os.environ.get("FUZZ_SERVER_LOG") or os.path.join(TOOLING, "log-debug.txt")

CLASSES = ["c0", "c1", "c2", "c3", "c4", "c5", "c6"]
REFTABS = ["r0", "r1", "r2", "r3"]
ACTIONS = ["restrict", "cascade", "set null"]

SESSION_PREAMBLE = """\\set VERBOSITY verbose
SET lock_timeout = '3s';
SET statement_timeout = '30s';
SET deadlock_timeout = '100ms';
SET search_path = public, objects;
"""

# Messages that indicate a defect whatever their SQLSTATE.
BAD_MESSAGE = re.compile(
    r"cache lookup failed|could not open relation with OID|unrecognized|"
    r"unexpected|invalid memory|out of memory|stack depth|"
    r"relation \d+ |tuple concurrently|SPI_|failed to |bogus|corrupt|"
    r"no relation entry|could not find|wrong number of|missing chunk",
    re.IGNORECASE)
# ... except these, which stock PostgreSQL produces for the same statements.
KNOWN_BENIGN = re.compile(
    r"unexpected end of|unexpected EOF|"
    r"could not find array type|"                     # none seen; placeholder
    r"COPY file signature not recognized|"
    r"unrecognized configuration parameter|"
    r"tuple concurrently (updated|deleted)$",          # concurrent DDL in core
    re.IGNORECASE)
BAD_LOG = re.compile(r"TRAP:|PANIC:|was terminated by signal|was not closed|"
                     r"leaked|resource was not|server process .* exited with")

# Errors stock PostgreSQL raises when a statement races with the DROP of a
# table or function it mentions (using a table's row type or calling a
# function takes no lock on it).  They count as PostgreSQL's own only if
#   - the client saw no CONTEXT (so the statement that failed is the session's
#     own, not a query or function of the extension's),
#   - the error was not raised in one of the extension's source files, and
#   - the server's backtrace for that very error shows the extension only as
#     a hook that had handed over to the standard implementation.
# The fuzzer turns backtraces on for the functions named here; an error
# without a backtrace counts against the extension.
CORE_RACE = re.compile(r"could not open relation with OID \d+|"
                       r"cache lookup failed for (function|relation|type) \d+")
CATALOG_RACE = re.compile(r"tuple concurrently (updated|deleted)")
BACKTRACE_FUNCTIONS = ("ExecGrant_Relation,relation_open,simplify_function,func_volatile,func_parallel,func_strict,"
                       "get_func_rettype,get_func_retset,get_func_leakproof,get_func_nargs,"
                       "get_func_namespace,get_func_name,fmgr_info_cxt_security,"
                       "lookup_type_cache,get_rel_type_id,has_subclass,BogusFree,get_typlenbyval,PrepareInvalidationState")

LOG_DATABASE = re.compile(r"^\S+ \S+ \S+ \[\d+\] (fz_\w+) ")
EXTENSION_SOURCES = re.compile(r"\b(classinfo|deref|ref|rewrite|ri|util)\.c:\d+")
ERROR_LINE = re.compile(r"(?:ERROR|FATAL|PANIC):\s+([0-9A-Z]{5}):\s+(.*)")
LOST = re.compile(r"connection to server was lost|server closed the connection|"
                  r"could not connect|terminating connection")

# One plpgsql block, run as superuser; every violation is one WARNING line
# starting with INVARIANT.  The checks deliberately avoid the extension's own
# predicates where plain SQL can serve as an independent oracle.
# Is there a table, not a class, without a NOT NULL that its parent has?
NULLABLE_CHILDREN = """
SELECT EXISTS (SELECT FROM pg_inherits i
	JOIN pg_attribute p ON p.attrelid = i.inhparent AND p.attnotnull AND NOT p.attisdropped
	JOIN pg_attribute c ON c.attrelid = i.inhrelid AND c.attname = p.attname AND NOT c.attnotnull
	WHERE NOT EXISTS (SELECT FROM objects.classes WHERE class = i.inhrelid))
"""

INVARIANTS = r"""
SET search_path = public, objects;
SET pg_objects.deref_join = off;
DO $inv$
DECLARE
    c record;  r record;  t regclass;
    n bigint;  a text;  b text;
    cols text;  expected text;  root regclass;
BEGIN
    -- I0: whatever inherits from a class is a class
    FOR c IN SELECT i.inhrelid::regclass AS child, i.inhparent::regclass AS parent
             FROM pg_inherits i
             WHERE objects.self_column(i.inhparent) IS NOT NULL
               AND objects.self_column(i.inhrelid) IS NULL LOOP
        RAISE WARNING 'INVARIANT I0: % inherits class % but is not a class', c.child, c.parent;
    END LOOP;

    -- I1: identities are present, truthful and unique over each hierarchy
    FOR c IN SELECT class, identity_column FROM objects.classes
             WHERE NOT EXISTS (SELECT FROM pg_inherits i WHERE i.inhrelid = class
                               AND objects.self_column(i.inhparent) IS NOT NULL) LOOP
        EXECUTE format('SELECT count(*) FROM %s WHERE %I IS NULL OR objects.ref_class(%I) <> tableoid',
                       c.class, c.identity_column, c.identity_column) INTO n;
        IF n > 0 THEN
            RAISE WARNING 'INVARIANT I1: % rows of hierarchy % have a null or untruthful identity', n, c.class;
        END IF;
        EXECUTE format('SELECT count(*) FROM (SELECT 1 FROM %s GROUP BY %I HAVING count(*) > 1) d',
                       c.class, c.identity_column) INTO n;
        IF n > 0 THEN
            RAISE WARNING 'INVARIANT I1: % duplicate identities in hierarchy %', n, c.class;
        END IF;
    END LOOP;

    -- I2: a checked, scoped reference never dangles and never leaves its scope
    FOR r IN SELECT "table" AS tbl, "column" AS col, scope,
                    objects.self_column(scope) AS selfcol
             FROM objects.reference_columns
             WHERE checked AND scope IS NOT NULL LOOP
        -- never outside its scope: the scope is a CHECK constraint
        -- (a reference into a table that has been dropped names no class;
        -- it is a dangling one, counted below)
        EXECUTE format('SELECT count(*) FROM ONLY %s x WHERE x.%I IS NOT NULL '
                       'AND EXISTS (SELECT 1 FROM pg_class pc WHERE pc.oid = objects.ref_class(x.%I)) '
                       'AND NOT EXISTS (SELECT 1 FROM objects.subclasses(%L::regclass) sc '
                       '                WHERE sc = objects.ref_class(x.%I))',
                       r.tbl, r.col, r.col, r.scope, r.col) INTO n;
        IF n > 0 THEN
            RAISE WARNING 'INVARIANT I2: % references outside the scope in %.% (scope %)', n, r.tbl, r.col, r.scope;
        END IF;
        -- Never dangling.  Exempt is only what the README documents: a
        -- reference into a table of another owner is not enforced while the
        -- referencing table's owner lacks the REFERENCES privilege, which the
        -- DDL clients revoke and grant at will.  A superuser never lacks it.
        -- For a dropped table the privilege on the scope decided.
        EXECUTE format('SELECT count(*) FROM ONLY %s x WHERE x.%I IS NOT NULL '
                       'AND NOT EXISTS (SELECT 1 FROM %s s WHERE s.%I = x.%I) '
                       'AND NOT EXISTS (SELECT 1 FROM pg_class tc, pg_class fc, pg_roles fr '
                       '                WHERE fc.oid = %L::regclass '
                       '                  AND fr.oid = fc.relowner AND NOT fr.rolsuper '
                       '                  AND tc.relowner <> fc.relowner '
                       '                  AND tc.oid = CASE WHEN EXISTS (SELECT 1 FROM pg_class g '
                       '                        WHERE g.oid = objects.ref_class(x.%I)) '
                       '                      THEN objects.ref_class(x.%I)::oid ELSE %L::regclass::oid END)',
                       r.tbl, r.col, r.scope, r.selfcol, r.col, r.tbl, r.col, r.col, r.scope) INTO n;
        IF n > 0 THEN
            RAISE WARNING 'INVARIANT I2: % dangling references in %.% (scope %)', n, r.tbl, r.col, r.scope;
        END IF;
        -- I4: probing and joining agree, and agree with a hand-written join
        EXECUTE format('SELECT md5(coalesce(string_agg(v, '','' ORDER BY v), '''')) FROM '
                       '(SELECT x.%I::text || ''='' || coalesce((x.%I::%s)::text, ''~'') AS v FROM ONLY %s x) q',
                       r.col, r.col, r.scope, r.tbl) INTO a;
        SET LOCAL pg_objects.deref_join = on;
        EXECUTE format('SELECT md5(coalesce(string_agg(v, '','' ORDER BY v), '''')) FROM '
                       '(SELECT x.%I::text || ''='' || coalesce((x.%I::%s)::text, ''~'') AS v FROM ONLY %s x) q',
                       r.col, r.col, r.scope, r.tbl) INTO b;
        SET LOCAL pg_objects.deref_join = off;
        EXECUTE format('SELECT md5(coalesce(string_agg(v, '','' ORDER BY v), '''')) FROM '
                       '(SELECT x.%I::text || ''='' || coalesce((s.*)::text, ''~'') AS v '
                       ' FROM ONLY %s x LEFT JOIN %s s ON s.%I = x.%I) q',
                       r.col, r.tbl, r.scope, r.selfcol, r.col) INTO expected;
        IF a IS DISTINCT FROM b OR a IS DISTINCT FROM expected THEN
            RAISE WARNING 'INVARIANT I4: dereferencing %.% gives probe=% join=% oracle=%', r.tbl, r.col, a, b, expected;
        END IF;
    END LOOP;

    -- I5: every table a checked reference can point into is guarded, and
    -- every table holding such a column checks it
    FOR r IN SELECT rc."table" AS tbl, rc."column" AS col, rc.scope, s AS target
             FROM objects.reference_columns rc, objects.subclasses(rc.scope) s
             WHERE rc.checked AND rc.scope IS NOT NULL
               AND (SELECT count(*) FROM pg_trigger g WHERE g.tgrelid = s
                    AND g.tgname LIKE 'objects\_ref\_guard%') <> 4 LOOP
        RAISE WARNING 'INVARIANT I5: % (in the scope of %.%) lacks guard triggers', r.target, r.tbl, r.col;
    END LOOP;
    FOR r IN SELECT rc."table" AS tbl, rc."column" AS col, i.inhrelid::regclass AS child
             FROM objects.reference_columns rc
             JOIN pg_inherits i ON i.inhparent = rc."table"
             -- (checks whose scope went, by hand or with its class in a DROP
             -- ... CASCADE, stay where they are and are not handed down)
             WHERE rc.checked AND rc.scope IS NOT NULL
               AND NOT EXISTS (SELECT FROM objects.reference_columns kid
                               WHERE kid."table" = i.inhrelid AND kid."column" = rc."column" AND kid.checked) LOOP
        RAISE WARNING 'INVARIANT I5: % inherits checked column %.% unchecked', r.child, r.tbl, r.col;
    END LOOP;

    -- I3: a key registry holds exactly the keys of its hierarchy
    FOR r IN SELECT k.oid::regclass AS reg, k.relname, k.relnamespace,
                    (SELECT string_agg(quote_ident(att.attname), ', ' ORDER BY u.ord)
                     FROM pg_index i
                     CROSS JOIN LATERAL unnest(i.indkey::int2[]) WITH ORDINALITY AS u(attnum, ord)
                     JOIN pg_attribute att ON att.attrelid = i.indrelid AND att.attnum = u.attnum
                     WHERE i.indrelid = k.oid AND i.indisprimary) AS cols
             FROM pg_class k
             JOIN pg_description d ON d.classoid = 'pg_class'::regclass AND d.objoid = k.oid
                  AND d.objsubid = 0 AND d.description LIKE 'pg\_objects key registry:%'
             WHERE k.relkind = 'r' LOOP
        expected := NULL;
        FOR t IN SELECT tg.tgrelid::regclass FROM pg_trigger tg
                 JOIN pg_proc p ON p.oid = tg.tgfoid AND p.pronamespace = r.relnamespace
                 WHERE tg.tgname = 'objects_hkey_' || r.relname LOOP
            expected := concat_ws(' UNION ALL ', expected,
                format('SELECT %s, tableoid::regclass AS holder FROM ONLY %s WHERE ROW(%s) IS NOT NULL',
                       r.cols, t, r.cols));
            -- every table below a keyed table is keyed
            FOR root IN SELECT s FROM objects.subclasses(t) s
                        WHERE NOT EXISTS (SELECT 1 FROM pg_trigger g
                                          WHERE g.tgrelid = s AND g.tgname = 'objects_hkey_' || r.relname) LOOP
                RAISE WARNING 'INVARIANT I3: table % is below % but not covered by key registry %', root, t, r.reg;
            END LOOP;
        END LOOP;
        IF expected IS NULL THEN
            -- left by a role that could not write to the registry when it
            -- dropped the last table (README): keys of tables that are gone
            EXECUTE format('SELECT count(*) FROM %s k WHERE EXISTS (SELECT FROM pg_class c WHERE c.oid = k.holder)',
                           r.reg) INTO n;
            IF n > 0 THEN
                RAISE WARNING 'INVARIANT I3: registry % has % keys but no table feeds it', r.reg, n;
            END IF;
            CONTINUE;
        END IF;
        -- Keys of a table that no longer exists do not count: a role that
        -- could not write to the registry dropped the table (the fuzzer's
        -- second role does), and they are replaced when next used (README).
        EXECUTE format('SELECT count(*) FROM ((SELECT %s, holder FROM %s k '
                       'WHERE EXISTS (SELECT FROM pg_class c WHERE c.oid = k.holder) EXCEPT ALL (%s)) '
                       'UNION ALL ((%s) EXCEPT ALL SELECT %s, holder FROM %s)) d',
                       r.cols, r.reg, expected, expected, r.cols, r.reg) INTO n;
        IF n > 0 THEN
            RAISE WARNING 'INVARIANT I3: registry % differs from its hierarchy in % keys', r.reg, n;
        END IF;
    END LOOP;
END
$inv$;
"""


def psql(db, script_path=None, sql=None, timeout=None):
    """Run psql on a file or a command string; return (stdout+stderr, timed_out)."""
    cmd = ["psql", "-X", "-q", "-d", db]
    if script_path is not None:
        cmd += ["-f", script_path]
    else:
        cmd += ["-c", sql]
    try:
        done = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=timeout, check=False)
    except subprocess.TimeoutExpired as exc:
        return (exc.stdout or b"").decode("utf-8", "replace"), True
    return done.stdout.decode("utf-8", "replace"), False


def must(db, sql):
    """Run administrative SQL that has to succeed."""
    out, timed_out = psql(db, sql=sql, timeout=300)
    if timed_out or "ERROR" in out or "FATAL" in out:
        raise RuntimeError("administrative SQL failed: %s\n%s" % (sql, out))
    return out


def setup_sql(rng):
    """The starting schema of a ddl/soak round."""
    lines = [
        "CREATE EXTENSION pg_objects;",
        "SET search_path = public, objects;",
        "CREATE SCHEMA s2;",
        "CREATE TABLE c0 (name text, k1 int, k2 text, peer ref);",
        "CREATE TABLE c1 (e1 int) INHERITS (c0);",
        "CREATE TABLE c2 (e2 text) INHERITS (c0);",
        "CREATE TABLE c3 (e3 int) INHERITS (c1);",
        "SELECT create_class('c0');",
        "SELECT reference('c0', 'peer', 'c0', 'set null');",
    ]
    for i, tab in enumerate(REFTABS[:3]):
        lines.append("CREATE TABLE %s (id serial PRIMARY KEY, t ref, note text);" % tab)
        lines.append("SELECT reference('%s', 't', '%s', '%s', true, %s);" % (
            tab, rng.choice(CLASSES[:4]), ACTIONS[i % 3], rng.choice(["true", "false"])))
    if rng.random() < 0.7:
        lines.append("SELECT create_key('c0', 'k1');")
    if rng.random() < 0.3:
        lines.append("SELECT create_key('c1', 'k1', 'k2');")
    for cls in CLASSES[:4]:
        lines.append("INSERT INTO %s (name, k1, k2) SELECT 'n' || g, g + %d, 'x' FROM generate_series(1, 5) g "
                     "ON CONFLICT DO NOTHING;" % (cls, 100 * (1 + CLASSES.index(cls))))
    lines += [
        "GRANT ALL ON SCHEMA public, s2 TO fz_u;",
        "GRANT ALL ON ALL TABLES IN SCHEMA public TO fz_u;",
        "GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO fz_u;",
    ]
    return "\n".join(lines) + "\n"


class Generator:
    """Random statements over a fixed pool of names.

    Nothing is tracked: a statement about a table that does not exist at that
    moment simply fails, which is itself a path worth exercising.
    """

    def __init__(self, rng, ddl_weight, gentle=False):
        self.rng = rng
        self.ddl_weight = ddl_weight
        self.gentle = gentle            # soak: keep the starting schema alive

    # -- small pieces ------------------------------------------------------
    def cls(self):
        # a soak works mostly on the tables that are always there
        if self.gentle and self.rng.random() < 0.9:
            return self.rng.choice(CLASSES[:4])
        return self.rng.choice(CLASSES)

    def tab(self):
        if self.gentle and self.rng.random() < 0.9:
            return self.rng.choice(REFTABS[:3])
        return self.rng.choice(REFTABS)

    def num(self, hi=40):
        return self.rng.randint(1, hi)

    def a_ref(self):
        r = self.rng.random()
        if r < 0.5:
            return "(SELECT self FROM %s ORDER BY random() LIMIT 1)" % self.cls()
        if r < 0.85:
            return "make_ref('%s', %d)" % (self.cls(), self.num())
        if r < 0.93:
            return "NULL"
        if r < 0.96:
            # a reference into a table that is gone, and a forged table OID
            return self.rng.choice(["'0:%d'::ref" % self.num(),
                                    "make_ref(%d::oid::regclass, 1)" % self.rng.randint(900000, 999999)])
        return "make_ref('%s', %d)" % (self.rng.choice(["pg_class", "r0", "c0_self_seq", "s2.c1"]), self.num())

    def only(self):
        return "ONLY " if self.rng.random() < 0.2 else ""

    # -- DML ---------------------------------------------------------------
    def dml(self):
        r = self.rng
        pick = r.random()
        c = self.cls()
        t = self.tab()
        if pick < 0.20:
            return "INSERT INTO %s (name, k1, k2, peer) VALUES ('n%d', %s, '%s', %s)%s;" % (
                c, self.num(), r.choice([str(self.num()), "NULL"]), r.choice("xyz"),
                r.choice(["NULL", self.a_ref()]), r.choice(["", " ON CONFLICT DO NOTHING"]))
        if pick < 0.25:
            return "INSERT INTO %s (self, name, k1) VALUES (make_ref('%s', %d), 'forged', %d);" % (
                c, self.cls(), self.num(), self.num(1000))
        if pick < 0.37:
            return "UPDATE %s%s SET k1 = %s, k2 = '%s' WHERE k1 %% 7 = %d;" % (
                self.only(), c, r.choice([str(self.num()), "k1 + 1", "NULL"]), r.choice("xyz"), r.randint(0, 6))
        if pick < 0.42:
            return "UPDATE %s%s SET self = make_ref('%s', %d) WHERE ref_id(self) = %d;" % (
                self.only(), c, r.choice([c, self.cls()]), self.num(), self.num())
        if pick < 0.47:
            return "UPDATE %s SET peer = %s WHERE ref_id(self) %% 5 = %d;" % (c, self.a_ref(), r.randint(0, 4))
        if pick < 0.57:
            return "DELETE FROM %s%s WHERE ref_id(self) %% 6 = %d;" % (self.only(), c, r.randint(0, 5))
        if pick < 0.59:
            return r.choice([
                "TRUNCATE %s%s%s;" % (self.only(), c, r.choice(["", " CASCADE"])),
                "TRUNCATE %s, %s, %s;" % (c, self.cls(), t)])
        if pick < 0.74:
            return "INSERT INTO %s (t, note) VALUES (%s, 'v');" % (t, self.a_ref())
        if pick < 0.84:
            return "UPDATE %s SET t = %s WHERE id %% 4 = %d;" % (t, self.a_ref(), r.randint(0, 3))
        if pick < 0.90:
            return "DELETE FROM %s WHERE id %% 5 = %d;" % (t, r.randint(0, 4))
        return self.query()

    def query(self):
        r = self.rng
        t = self.tab()
        c = self.cls()
        mode = "SET pg_objects.deref_join = %s; " % r.choice(["off", "auto", "on"])
        pick = r.random()
        if pick < 0.35:
            return mode + "SELECT count(*), count((t::%s).name), max((t::%s).k1) FROM %s;" % (c, c, t)
        if pick < 0.6:
            return mode + "SELECT t ->> 'name', t -> 'peer' ->> 'k1', to_json(t) IS NULL, ref_exists(t) FROM %s LIMIT 5;" % t
        if pick < 0.8:
            return mode + "SELECT count(*) FROM %s a WHERE ((a.peer::%s).peer::c0).k1 > %d;" % (c, self.cls(), self.num())
        return ("BEGIN; " + mode + "DECLARE cur CURSOR FOR SELECT (t::%s).name, t ->> 'k2' FROM %s; "
                "FETCH 2 FROM cur; %s FETCH ALL FROM cur; COMMIT;" % (c, t, self.dml()))

    # -- DDL ---------------------------------------------------------------
    def ddl(self):
        r = self.rng
        c = self.cls()
        p = self.cls()
        t = self.tab()
        n = CLASSES.index(c)
        if self.gentle:
            extra = r.choice(CLASSES[4:])               # c0..c3 and r0..r2 stay
            base = r.choice(CLASSES[:4])
            return r.choice([
                lambda: "CREATE TABLE %s (e%s int) INHERITS (%s);" % (extra, extra[1], base),
                lambda: "DROP TABLE %s;" % extra,
                lambda: "DROP TABLE %s CASCADE;" % extra,
                lambda: "ALTER TABLE %s ADD COLUMN x%d int DEFAULT %d;" % (base, r.randint(1, 3), self.num()),
                lambda: "ALTER TABLE %s DROP COLUMN x%d;" % (base, r.randint(1, 3)),
                lambda: "SELECT create_key('%s', 'k1', 'k2');" % base,
                lambda: "SELECT drop_key('%s', 'k1', 'k2');" % base,
                lambda: "CREATE TABLE r3 (id serial PRIMARY KEY, t ref, note text);",
                lambda: "SELECT reference('r3', 't', '%s', '%s', %s, %s);" % (
                    base, r.choice(ACTIONS), r.choice(["true", "false"]), r.choice(["true", "false"])),
                lambda: "SELECT unreference('r3', 't');",
                lambda: "DROP TABLE r3;",
                lambda: "VACUUM %s;" % r.choice([base, t]),
                lambda: "ANALYZE %s;" % r.choice([base, t]),
                lambda: "REINDEX TABLE %s;" % base,
            ])()
        choices = [
            lambda: "CREATE TABLE %s (e%d int) INHERITS (%s);" % (c, n, p),
            lambda: "CREATE TABLE %s (e%d int) INHERITS (%s);" % (c, n, p),
            lambda: "CREATE TABLE %s (e%d int) INHERITS (%s);" % (c, n, p),
            lambda: "CREATE TABLE %s (e%d int) INHERITS (%s);" % (c, n, p),
            lambda: "CREATE TABLE %s (e%d int) INHERITS (%s, %s);" % (c, n, p, self.cls()),
            lambda: "CREATE TABLE %s (LIKE %s); ALTER TABLE %s INHERIT %s;" % (c, p, c, p),
            lambda: "CREATE TABLE %s (name text, k1 int, k2 text, peer ref); SELECT create_class('%s');" % (c, c),
            lambda: "CREATE TEMP TABLE tmp_%s () INHERITS (%s);" % (c, p),
            lambda: "CREATE UNLOGGED TABLE %s () INHERITS (%s);" % (c, p),
            lambda: "DROP TABLE %s%s;" % (r.choice(CLASSES[1:]), r.choice(["", "", " CASCADE"])),
            lambda: "ALTER TABLE %s NO INHERIT %s;" % (c, p),
            lambda: "ALTER TABLE %s INHERIT %s;" % (c, p),
            lambda: "ALTER TABLE %s SET SCHEMA s2;" % c,
            lambda: "ALTER TABLE s2.%s SET SCHEMA public;" % c,
            lambda: 'ALTER TABLE %s RENAME TO "C %d";' % (c, n),
            lambda: 'ALTER TABLE "C %d" RENAME TO %s;' % (n, c),
            lambda: "ALTER TABLE %s ADD COLUMN x%d int DEFAULT %d;" % (c, r.randint(1, 3), self.num()),
            lambda: "ALTER TABLE %s DROP COLUMN x%d;" % (c, r.randint(1, 3)),
            lambda: "ALTER TABLE %s ALTER COLUMN k1 TYPE %s;" % (c, r.choice(["bigint", "int", "numeric"])),
            lambda: "ALTER TABLE %s RENAME COLUMN self TO oid_%d;" % (c, n),
            lambda: "ALTER TABLE %s RENAME COLUMN oid_%d TO self;" % (c, n),
            lambda: "SELECT reference('%s', 't', '%s', '%s', %s, %s);" % (
                t, c, r.choice(ACTIONS), r.choice(["true", "true", "false"]), r.choice(["true", "false"])),
            lambda: "SELECT unreference('%s', 't');" % t,
            lambda: "SELECT reference('%s', 'peer', '%s', '%s');" % (c, p, r.choice(ACTIONS)),
            lambda: "SELECT unreference('%s', 'peer');" % c,
            lambda: "ALTER TABLE %s DROP CONSTRAINT %s_t_scope;" % (t, t),
            lambda: "DROP TABLE %s%s;" % (t, r.choice(["", " CASCADE"])),
            lambda: "CREATE TABLE %s (id serial PRIMARY KEY, t ref, note text);" % t,
            lambda: "CREATE TABLE %s (id serial PRIMARY KEY, t ref, note text);" % t,
            lambda: "CREATE TABLE %s (id serial PRIMARY KEY, t ref, note text);" % t,
            lambda: "SELECT create_key('%s', 'k1');" % c,
            lambda: "SELECT create_key('%s', 'k1', 'k2');" % c,
            lambda: "SELECT drop_key('%s', 'k1');" % c,
            lambda: "SELECT drop_key('%s', 'k1', 'k2');" % c,
            lambda: "SELECT create_class('%s');" % c,
            # foreign keys on a registry in the forms that matter to whoever
            # writes it: with an action, deferrable, deferred
            lambda: "CREATE TABLE fk_%s (k1 int REFERENCES %s_k1_hkey%s);" % (
                c, c, self.rng.choice(["", "", " ON DELETE CASCADE", " ON DELETE SET NULL",
                                       " DEFERRABLE", " DEFERRABLE INITIALLY DEFERRED"])),
            lambda: "INSERT INTO fk_%s SELECT k1 FROM %s_k1_hkey ORDER BY random() LIMIT 2;" % (c, c),
            lambda: "DROP TABLE fk_%s;" % c,
            lambda: "VACUUM %s;" % c,
            lambda: "ANALYZE %s;" % r.choice([c, t]),
            lambda: "REINDEX TABLE %s;" % r.choice([c, t]),
            lambda: "DISCARD ALL; SET search_path = public, objects; SET lock_timeout = '3s'; "
                    "SET statement_timeout = '30s';",
            lambda: "SELECT * FROM classes; SELECT * FROM reference_columns;",
            lambda: "SELECT rebind_casts();",
            lambda: "ALTER TABLE %s OWNER TO %s;" % (r.choice([c, t]), r.choice(["fz_u", "CURRENT_USER"])),
            lambda: "REVOKE REFERENCES ON %s FROM fz_u;" % c,
            lambda: "GRANT ALL ON %s TO fz_u;" % r.choice([c, t]),
            lambda: "ALTER TABLE %s DISABLE TRIGGER objects_ref_guard_act;" % c,
            lambda: "ALTER TABLE %s ENABLE TRIGGER objects_ref_guard_act;" % c,
            # changes that would undermine identities or keys: refused
            lambda: "ALTER TABLE %s ALTER self DROP DEFAULT, NO INHERIT %s;" % (c, p),
            lambda: "ALTER TABLE %s ALTER self DROP NOT NULL;" % c,
            lambda: "ALTER TABLE %s ALTER CONSTRAINT %s_self_identity NOT ENFORCED;" % (c, c),
            lambda: "ALTER TABLE %s SET UNLOGGED;" % r.choice([c, t, c + "_k1_hkey"]),
            lambda: "ALTER TABLE %s DROP COLUMN k2;" % c,
            # triggers that change the row again, before and after the key's own
            lambda: "CREATE OR REPLACE FUNCTION again() RETURNS trigger LANGUAGE plpgsql AS "
                    "$$ BEGIN IF pg_trigger_depth() < 2 THEN EXECUTE format('UPDATE %%s SET k1 = k1 + 1 "
                    "WHERE self = $1', tg_relid::regclass) USING new.self; END IF; RETURN NULL; END $$; "
                    "CREATE TRIGGER %s AFTER INSERT OR UPDATE OF k2 ON %s FOR EACH ROW EXECUTE FUNCTION again();" % (
                        r.choice(["a_again", "z_again"]), c),
            lambda: "DROP TRIGGER %s ON %s;" % (r.choice(["a_again", "z_again"]), c),
            # a new child of a referencing table that brings references along
            lambda: "BEGIN; CREATE TABLE %s_kid () INHERITS (%s); INSERT INTO %s_kid (t, note) VALUES (%s, 'kid'); COMMIT;" % (
                t, t, t, self.a_ref()),
            lambda: "DROP TABLE %s_kid;" % t,
        ]
        return r.choice(choices)()

    def statement(self):
        return self.ddl() if self.rng.random() < self.ddl_weight else self.dml()

    def unit(self):
        """One statement, or a transaction block with savepoints."""
        r = self.rng
        if r.random() < 0.6:
            return self.statement()
        level = r.choice(["", "", " ISOLATION LEVEL REPEATABLE READ", " ISOLATION LEVEL SERIALIZABLE"])
        parts = ["BEGIN%s;" % level]
        if r.random() < 0.3:
            parts.append("SET CONSTRAINTS ALL DEFERRED;")
        open_savepoints = 0
        for _ in range(r.randint(1, 6)):
            roll = r.random()
            if roll < 0.15:
                open_savepoints += 1
                parts.append("SAVEPOINT s%d;" % open_savepoints)
            elif roll < 0.25 and open_savepoints:
                parts.append("ROLLBACK TO s%d;" % r.randint(1, open_savepoints))
            elif roll < 0.30 and open_savepoints:
                parts.append("RELEASE s%d;" % open_savepoints)
                open_savepoints -= 1
            else:
                statement = self.statement()
                if "VACUUM" in statement or "DISCARD" in statement or "BEGIN" in statement:
                    statement = self.dml() if "BEGIN" not in statement else "SELECT 1;"
                    if "BEGIN" in statement:
                        statement = "SELECT 1;"
                parts.append(statement)
        parts.append(r.choice(["COMMIT;", "COMMIT;", "ROLLBACK;"]))
        return "\n".join(parts)


def input_script(rng, workdir):
    """Statements that feed odd values to the ref type and its functions."""
    atoms = ["c0", "c1", "public.c1", "s2.c9", "pg_class", "pg_catalog.pg_class", "nosuch",
             '"C 9"', '"', "'", ":", "::", ".", "-", "+", " ", "\t", "0", "1", "42",
             "9223372036854775807", "9223372036854775808", "-9223372036854775808",
             "18446744073709551616", "1e5", "0x10", "é", "\\", "c0_self_seq", "r0", "r0_pkey", ""]
    oid_sources = [
        "(SELECT oid FROM pg_class ORDER BY random() LIMIT 1)",
        "(SELECT oid FROM pg_class WHERE relkind = '%s' ORDER BY random() LIMIT 1)" % rng.choice("rivSmtcf"),
        "0", "1", "4294967295", str(rng.randint(100000, 4000000000)),
    ]
    lines = [SESSION_PREAMBLE]
    for _ in range(600):
        text = "".join(rng.choice(atoms) for _ in range(rng.randint(1, 4)))
        lines.append("SELECT $fz$%s$fz$::ref;" % text.replace("$fz$", ""))
    for _ in range(300):
        cls = rng.choice(CLASSES[:4])
        ident = rng.choice([rng.randint(-5, 50), rng.getrandbits(63), -rng.getrandbits(63), 0])
        lines.append("SELECT 'ROUNDTRIP FAIL' WHERE NOT (SELECT r = r::text::ref AND ref_class(r) = '%s'::regclass "
                     "AND ref_id(r) = %d AND ref_cmp(r, r) = 0 AND ref_hash(r) = ref_hash(r::text::ref) "
                     "FROM (SELECT make_ref('%s', %d) AS r) q);" % (cls, ident, cls, ident))
    for _ in range(400):
        source = rng.choice(oid_sources)
        lines.append("SELECT ref_exists(x), x ->> 'name', x -> 'peer', to_json(x) IS NULL, (x::c0).name, "
                     "(x::%s).k1, is_of(x, 'c0'), ref_is_self(x, %s::oid), x::text "
                     "FROM (SELECT make_ref(%s::oid::regclass, %d) AS x OFFSET 0) q;" % (
                         rng.choice(CLASSES[:4]), rng.choice(oid_sources), source, rng.randint(-3, 30)))
        lines.append("SELECT deref(make_ref(%s::oid::regclass, %d), NULL::%s);" % (
            source, rng.randint(1, 9), rng.choice(["c0", "c3", "r0", "pg_class", "int", "record"])))
        lines.append("SELECT x ->> %s, x -> %s FROM (SELECT self AS x FROM c0 LIMIT 3) q;" % (
            rng.choice(["'name'", "'nosuch'", "''", "'peer'", "NULL", "'tableoid'", "'ctid'", "'........pg.dropped.1........'"]),
            rng.choice(["'name'", "'peer'", "'self'", "NULL", "''"])))
    # ordering, hashing and indexes agree with each other
    lines.append("CREATE TEMP TABLE fz_refs AS SELECT make_ref(c, i) AS r FROM "
                 "(SELECT oid::regclass AS c FROM pg_class ORDER BY random() LIMIT 12) k, "
                 "unnest(ARRAY[-9223372036854775807, -1, 0, 1, 2, 4294967295, 4294967296, 9223372036854775807]) i;")
    lines.append("INSERT INTO fz_refs SELECT r FROM fz_refs; INSERT INTO fz_refs VALUES (NULL);")
    lines.append("SELECT 'ORDER FAIL' WHERE EXISTS (SELECT 1 FROM fz_refs a, fz_refs b WHERE "
                 "(a.r < b.r) <> (ref_cmp(a.r, b.r) < 0) OR (a.r = b.r) <> (ref_cmp(a.r, b.r) = 0) "
                 "OR (a.r > b.r) <> (ref_cmp(b.r, a.r) < 0) OR (a.r <= b.r) <> NOT (a.r > b.r) "
                 "OR (a.r >= b.r) <> NOT (a.r < b.r) OR (a.r <> b.r) = (a.r = b.r) "
                 "OR ((a.r = b.r) AND ref_hash(a.r) <> ref_hash(b.r)) "
                 "OR ((a.r = b.r) AND ref_hash_extended(a.r, 7) <> ref_hash_extended(b.r, 7)) "
                 "OR (a.r::text = b.r::text) <> (a.r = b.r));")
    lines.append("SELECT 'TRANSITIVITY FAIL' WHERE EXISTS (SELECT 1 FROM fz_refs a, fz_refs b, fz_refs c "
                 "WHERE a.r < b.r AND b.r < c.r AND NOT a.r < c.r);")
    lines.append("CREATE TEMP TABLE fz_sorted AS SELECT r, row_number() OVER (ORDER BY r) AS n FROM fz_refs;")
    lines.append("SELECT 'SORT FAIL' WHERE EXISTS (SELECT 1 FROM fz_sorted a, fz_sorted b WHERE a.n < b.n AND a.r > b.r);")
    lines.append("CREATE INDEX ON fz_refs USING btree (r); CREATE INDEX ON fz_refs USING hash (r); ANALYZE fz_refs;")
    for method in ("enable_seqscan", "enable_indexscan"):
        lines.append("SET %s = off;" % method)
        lines.append("SELECT 'INDEX FAIL' WHERE EXISTS (SELECT 1 FROM (SELECT DISTINCT r FROM fz_sorted) v "
                     "WHERE (SELECT count(*) FROM fz_refs f WHERE f.r = v.r) <> "
                     "(SELECT count(*) FROM fz_sorted s WHERE s.r::text = v.r::text));")
        lines.append("RESET %s;" % method)
    lines.append("SELECT 'AGG FAIL' WHERE (SELECT min(r) FROM fz_refs) <> (SELECT r FROM fz_sorted WHERE n = 1) "
                 "OR (SELECT max(r) FROM fz_refs) <> (SELECT r FROM fz_sorted WHERE r IS NOT NULL ORDER BY n DESC LIMIT 1);")
    lines.append("SELECT 'GROUP FAIL' WHERE (SELECT count(*) FROM (SELECT r FROM fz_refs GROUP BY r) g) <> "
                 "(SELECT count(DISTINCT r::text) + 1 FROM fz_refs);")
    # binary input: a valid file, then mutated copies of it
    good = os.path.join(workdir, "refs.bin")
    lines.append("CREATE TEMP TABLE fz_bin (r ref);")
    lines.append("COPY (SELECT self FROM c0) TO '%s' (FORMAT binary);" % good)
    lines.append("COPY fz_bin FROM '%s' (FORMAT binary);" % good)
    lines.append("SELECT 'BINARY FAIL' WHERE (SELECT count(*) FROM fz_bin) <> (SELECT count(*) FROM c0) "
                 "OR EXISTS (SELECT r FROM fz_bin EXCEPT SELECT self FROM c0);")
    return "\n".join(lines) + "\n", good


def mutated_copies(rng, good, workdir, count):
    """Corrupted variants of a binary COPY file, and the script that loads them."""
    with open(good, "rb") as handle:
        data = bytearray(handle.read())
    lines = [SESSION_PREAMBLE, "CREATE TEMP TABLE fz_bin (r ref);"]
    for i in range(count):
        mutant = bytearray(data)
        for _ in range(rng.randint(1, 4)):
            position = rng.randrange(19, len(mutant))      # keep the file header
            action = rng.random()
            if action < 0.5:
                mutant[position] = rng.randrange(256)
            elif action < 0.75:
                del mutant[position:position + rng.randint(1, 6)]
            else:
                mutant[position:position] = bytes(rng.randrange(256) for _ in range(rng.randint(1, 6)))
        path = os.path.join(workdir, "mut%d.bin" % i)
        with open(path, "wb") as handle:
            handle.write(mutant)
        lines.append("COPY fz_bin FROM '%s' (FORMAT binary);" % path)
    lines.append("SELECT count(*) >= 0 FROM fz_bin WHERE r IS NULL OR ref_exists(r) OR r::text IS NOT NULL;")
    return "\n".join(lines) + "\n"


class Verdict:
    """What went wrong in a round, plus error statistics."""

    def __init__(self):
        self.problems = []
        self.pending_races = []         # (session, state, message), judged by scan_log
        self.core_races = 0
        self.notes = []
        self.inconclusive = None        # why the round proves nothing, if so
        self.backtraces = collections.defaultdict(collections.deque)
        self.log_carry = ""
        self.db = None                  # --shared: take log lines of this round's databases only
        self.states = collections.Counter()
        self.messages = collections.Counter()

    def scan_session(self, name, output, timed_out):
        if timed_out:
            self.problems.append("%s: session did not finish" % name)
        lines = output.splitlines()
        for number, line in enumerate(lines):
            if LOST.search(line):
                self.problems.append("%s: %s" % (name, line.strip()))
            if "FAIL" in line and "SELECT" not in line:
                self.problems.append("%s: property violated: %s" % (name, line.strip()))
            found = ERROR_LINE.search(line)
            if not found:
                continue
            state, message = found.group(1), found.group(2)
            location = "?"
            nested = False
            for later in lines[number + 1:number + 60]:
                if "LOCATION:" in later:
                    location = later.split("LOCATION:")[1].strip()
                    break
                if ERROR_LINE.search(later):
                    break
                if "CONTEXT:" in later:
                    nested = True
            ours = nested or bool(EXTENSION_SOURCES.search(location))
            self.states[state] += 1
            self.messages[(state, re.sub(r"\d+", "N", message)[:90])] += 1
            if state.startswith("XX") and CORE_RACE.fullmatch(message.strip()):
                self.pending_races.append((name, state, message.strip(), location, ours))
            elif state.startswith("XX") or state in ("P0002", "P0003", "P0004"):
                # GRANT and REVOKE take no lock on the table, so stock
                # PostgreSQL fails any concurrent ALTER TABLE this way, also
                # one that a function of the extension issues (the extension
                # itself never updates a catalog row directly).
                catalog_race = (CATALOG_RACE.fullmatch(message.strip()) is not None
                                and location.startswith(("simple_heap_update,", "simple_heap_delete,")))
                if not catalog_race and (ours or not KNOWN_BENIGN.search(message)):
                    self.problems.append("%s: internal error %s: %s (at %s)" % (name, state, message, location))
            elif state == "54000" and "enlargeStringInfo" in location and name == "mutants":
                # PostgreSQL before 18 reading a binary COPY field whose
                # length word says gigabytes: refused before any input
                # function of the extension is called
                pass
            elif BAD_MESSAGE.search(message) and not KNOWN_BENIGN.search(message):
                self.problems.append("%s: suspicious error %s: %s" % (name, state, message))

    @staticmethod
    def extension_is_innermost(frames):
        """Was the error raised by extension code, or by something it called?

        The extension's planner, executor and utility hooks are on every
        stack.  A frame of the extension (frames are innermost first) is
        such a bystander only if what it called is the standard_*
        implementation it hands over to, or contain_volatile_functions(), a
        planner check it runs on the query's expressions exactly as the
        planner will.  Any other frame of the extension makes the error the
        extension's, as does a query run through SPI: the session's own
        statements never run under SPI (see the CONTEXT rule above), and the
        check is repeated here in case the client's CONTEXT was missed.
        """
        judged = False
        for index, frame in enumerate(frames):
            if "(SPI_" in frame or "plpgsql" in frame:
                return True
            if "pg_objects" in frame:
                inner = frames[index - 1] if index > 0 else ""
                if "pg_objects" in inner:
                    continue        # one hook, several frames: the innermost was judged
                if judged and ("(expression_tree_mutator_impl" in inner or
                               "(expression_tree_walker_impl" in inner or
                               "(query_tree_mutator_impl" in inner or
                               "(query_tree_walker_impl" in inner):
                    continue        # the extension's own recursion over the tree
                if "(standard_" not in inner and "(contain_volatile_functions" not in inner:
                    return True
                judged = True
        return False

    def scan_invariants(self, where, output):
        for line in output.splitlines():
            if "INVARIANT" in line or "ERROR" in line or "FATAL" in line:
                self.problems.append("%s: %s" % (where, line.strip()))

    def ingest_log(self, text, final=True):
        """Take in a piece of the server log: fatal signs and backtraces.

        Unless `final`, the last entry may still be being written and is
        kept back for the next call.
        """
        text = self.log_carry + text
        self.log_carry = ""
        lines = text.splitlines(keepends=True)
        if not final:
            # keep back the last entry whole: its frames, the BACKTRACE line
            # above them and the line with the message above that
            cut = len(lines)
            while cut > 0 and lines[cut - 1].startswith("\t"):
                cut -= 1
            if cut > 0 and "BACKTRACE:" in lines[cut - 1]:
                cut -= 1
            cut = max(cut - 1, 0)
            self.log_carry = "".join(lines[cut:])
            lines = lines[:cut]
        lines = [line.rstrip("\r\n") for line in lines]
        for index, line in enumerate(lines):
            if self.db:
                # log_line_prefix names the database; a line of another
                # round's is that round's to judge (lines without a database,
                # the postmaster's, are everybody's)
                other = LOG_DATABASE.search(line)
                if other and other.group(1) not in (self.db, self.db + "_copy"):
                    continue
            if BAD_LOG.search(line):
                self.problems.append("server log: %s" % line.strip()[:300])
            if "ERROR:  " in line and index + 1 < len(lines) and "BACKTRACE:" in lines[index + 1]:
                frames = []
                for frame in lines[index + 2:]:
                    if not frame.startswith("\t"):
                        break
                    frames.append(frame)
                self.backtraces[line.split("ERROR:  ", 1)[1]].append(frames)

    def judge_races(self):
        """Attribute each drop-race error; each backtrace serves one error."""
        for name, state, message, location, ours in self.pending_races:
            frames = self.backtraces[message].popleft() if self.backtraces[message] else None
            if ours:
                reason = "raised in the extension's own code or queries"
            elif not frames:
                reason = "no backtrace found"
            elif self.extension_is_innermost(frames):
                reason = "raised under pg_objects code"
            else:
                self.core_races += 1
                continue
            self.problems.append("%s: internal error %s: %s (at %s; %s)" % (name, state, message, location, reason))
        self.pending_races = []

    def scan_log(self, offset):
        with open(SERVER_LOG, "rb") as handle:
            handle.seek(offset)
            self.ingest_log(handle.read().decode("utf-8", "replace"))
        self.judge_races()


def follow_log(stop, verdict, lock, period):
    """Soak: take the server log in as it grows, and keep it from growing.

    Every failed statement is logged, which over hours would fill the disk.
    Lines written between the read and the truncation are lost; a backtrace
    lost that way leaves its error unattributed, which fails the round.
    """
    offset = os.path.getsize(SERVER_LOG)
    while True:
        last = stop.wait(period)
        with open(SERVER_LOG, "rb") as handle:
            handle.seek(offset)
            fresh = handle.read()
            offset += len(fresh)
            if offset > 20 * 1024 * 1024:
                fresh += handle.read()      # keep what gets lost as little as can be
                os.truncate(SERVER_LOG, 0)
                offset = 0
        with lock:
            verdict.ingest_log(fresh.decode("utf-8", "replace"), final=last)
        if last:
            return


def sample_memory(stop, samples, period):
    """Record the largest private memory among server backends every `period` seconds."""
    while not stop.wait(period):
        out = subprocess.run(["ps", "-C", "postgres", "-o", "pid=,args="], stdout=subprocess.PIPE,
                             check=False).stdout.decode("utf-8", "replace")
        sizes = []
        for line in out.splitlines():
            if " fz_" not in line:
                continue
            try:
                # private memory only: the resident set also counts every
                # shared buffer the backend has touched so far
                with open("/proc/%s/status" % line.split()[0]) as handle:
                    sizes.extend(int(row.split()[1]) for row in handle if row.startswith("RssAnon:"))
            except (OSError, ValueError, IndexError):
                pass
        if sizes:
            samples.append((time.time(), max(sizes), len(sizes)))


# What a session holds, apart from compiled PL/pgSQL functions and cached
# plans.  PostgreSQL keeps the compiled form of a trigger function for every
# table it ever fired on and for every version of the function, also after
# either is dropped, so with keys and tables coming and going that part grows
# without any fault of the extension's; the rest must not.  Left out as well
# is what the measuring query itself needs to list all those contexts; the
# session is idle otherwise, so nothing else is of that kind.
MEMORY_QUERY = ("ROLLBACK; RESET ROLE; SELECT 'FZMEM', "
                "sum(total_bytes) FILTER (WHERE name NOT IN ('PL/pgSQL function', 'CachedPlan', "
                "'CachedPlanSource', 'CachedPlanQuery', 'SPI Plan', 'ExprContext', 'tuplestore tuples', "
                "'ExecutorState', 'PortalContext', 'MessageContext') "
                # the extension's own saved plans (its referential queries all
                # use its operators by schema) are its to release: counted
                "OR ident LIKE '%OPERATOR(objects.%'), sum(total_bytes) "
                "FROM pg_backend_memory_contexts; "
                "SELECT 'FZTOP', name, count(*), (sum(total_bytes) / 1024)::bigint AS kb FROM pg_backend_memory_contexts "
                "WHERE name NOT IN ('PL/pgSQL function', 'CachedPlan', 'CachedPlanSource', 'CachedPlanQuery', "
                "'SPI Plan', 'ExprContext', 'tuplestore tuples', 'ExecutorState', 'PortalContext', "
                "'MessageContext') GROUP BY name ORDER BY 4 DESC LIMIT 4;\n")


def soak_client(db, name, seed, deadline, verdict, lock, steady):
    """One long-lived session fed random statements until the deadline.

    The session stays connected throughout, so that memory a backend fails to
    release shows up in the samples; its output is scanned as it arrives and
    not kept.
    """
    generator = Generator(random.Random(seed), 0.0 if steady else 0.01, gentle=True)
    started = time.time()
    # the first reading after a warm-up, so that it is a baseline and not
    # already part of what it is to be compared with
    marks = [started + min(120, (deadline - started) / 10), started + (deadline - started) / 2]
    role = b"SET ROLE fz_u;\n" if seed % 3 == 2 else b""
    memory = []
    largest = []
    process = subprocess.Popen(["psql", "-X", "-q", "-d", db], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def feed():
        try:
            process.stdin.write(SESSION_PREAMBLE.encode())
            process.stdin.write(role)
            while time.time() < deadline:
                process.stdin.write((generator.unit() + "\n").encode())
                if marks and time.time() > marks[0]:
                    del marks[0]
                    process.stdin.write(MEMORY_QUERY.encode() + role)
            process.stdin.write(MEMORY_QUERY.encode())
            process.stdin.close()
        except (BrokenPipeError, ValueError):
            with lock:
                verdict.problems.append("%s: session ended before the deadline" % name)

    feeder = threading.Thread(target=feed)
    feeder.start()
    batch = []
    for raw in process.stdout:
        if b"FZMEM" in raw and b"SELECT" not in raw:
            try:
                memory.append(tuple(int(field) for field in raw.decode().split("|")[1:3]))
            except ValueError:
                pass
        if b"FZTOP" in raw and b"SELECT" not in raw:
            largest.append(" ".join(raw.decode("utf-8", "replace").split("|")[1:]).split())
        batch.append(raw.decode("utf-8", "replace"))
        if len(batch) >= 5000:
            # do not part an error from the CONTEXT and LOCATION that follow it
            whole = max((index for index, line in enumerate(batch) if "LOCATION:" in line), default=len(batch) - 1)
            with lock:
                verdict.scan_session(name, "".join(batch[:whole + 1]), False)
            batch = batch[whole + 1:]
    with lock:
        verdict.scan_session(name, "".join(batch), False)
    feeder.join()
    process.wait()
    megabyte = 1024 * 1024
    with lock:
        if len(memory) < 3:
            verdict.problems.append("%s: memory was reported %d times, not 3" % (name, len(memory)))
        else:
            column = 1 if steady else 0     # without schema changes nothing at all may grow
            first, last = memory[0][column], memory[-1][column]
            verdict.notes.append("%s memory %s: %.1f -> %.1f -> %.1f MB (all: %.1f -> %.1f MB)" % (
                name, "in all" if steady else "without compiled functions and plans",
                first / megabyte, memory[1][column] / megabyte, last / megabyte,
                memory[0][1] / megabyte, memory[-1][1] / megabyte))
            verdict.notes.append("    largest at the end: " + "; ".join(
                "%s x%s %s kB" % (" ".join(item[:-2]), item[-2], item[-1]) for item in largest[-4:] if len(item) >= 3))
            # caches fill and contexts keep freed blocks, a few megabytes;
            # tables coming and going add catalog cache entries
            if last - first > (4 if steady else 8) * megabyte:
                verdict.problems.append("%s: session memory kept growing: %.1f MB -> %.1f MB" % (
                    name, first / megabyte, last / megabyte))


def run_round(mode, seed, args):
    """One round in a fresh database; returns a Verdict."""
    rng = random.Random(seed)
    db = "fz_%s_%d" % (mode, seed)
    workdir = os.path.join(args.work, "%s_%d" % (mode, seed))
    shutil.rmtree(workdir, ignore_errors=True)
    os.makedirs(workdir)
    verdict = Verdict()
    if args.shared:
        verdict.db = db
    log_offset = os.path.getsize(SERVER_LOG)

    must("postgres", "DROP DATABASE IF EXISTS %s" % db)
    must("postgres", "DROP DATABASE IF EXISTS %s_copy" % db)
    must("postgres", "CREATE DATABASE %s" % db)
    if args.log_statements:
        must("postgres", "ALTER DATABASE %s SET log_statement = 'all'" % db)
    setup_path = os.path.join(workdir, "setup.sql")
    with open(setup_path, "w") as handle:
        handle.write(setup_sql(rng))
    out, timed_out = psql(db, script_path=setup_path, timeout=300)
    if timed_out or "ERROR" in out:
        verdict.problems.append("setup failed: %s" % out[-600:])
        return verdict

    scripts = []
    if mode == "soak":
        # every failed statement is logged: leave out its text, and see follow_log()
        must("postgres", "ALTER DATABASE %s SET log_min_error_statement = 'panic'" % db)
        lock = threading.Lock()
        log_stop = threading.Event()
        follower = threading.Thread(target=follow_log, args=(log_stop, verdict, lock, 15))
        follower.start()
        deadline = time.time() + args.minutes * 60
        samples = []
        stop = threading.Event()
        sampler = threading.Thread(target=sample_memory, args=(stop, samples, 30), daemon=True)
        sampler.start()
        threads = [threading.Thread(target=soak_client,
                                    args=(db, "client%d" % client, seed * 1000 + client, deadline, verdict,
                                          lock, args.steady))
                   for client in range(args.clients)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        stop.set()
        sampler.join()
        time.sleep(1)
        log_stop.set()
        follower.join()
        verdict.judge_races()
        log_offset = os.path.getsize(SERVER_LOG)
        with open(os.path.join(args.work, "memory_%s_%d.csv" % (mode, seed)), "w") as handle:
            for when, rss, count in samples:
                handle.write("%d,%d,%d\n" % (when - samples[0][0], rss, count))
        if samples:
            print("    largest backend (private memory): %d MB at the start, %d MB at the end" % (
                samples[0][1] // 1024, samples[-1][1] // 1024), flush=True)
    elif mode == "input":
        text, good = input_script(rng, workdir)
        scripts.append(("input", text, False))
    else:
        clients = args.clients
        steps = args.steps
        ddl_weight = 0.12 if mode == "ddl" else 0.01
        for client in range(clients):
            generator = Generator(random.Random(seed * 1000 + client), ddl_weight)
            body = [SESSION_PREAMBLE]
            if client % 3 == 2:
                body.append("SET ROLE fz_u;")
            body.extend(generator.unit() for _ in range(steps))
            scripts.append(("client%d" % client, "\n".join(body) + "\n", True))

    paths = []
    for name, text, _ in scripts:
        path = os.path.join(workdir, name + ".sql")
        with open(path, "w") as handle:
            handle.write(text)
        paths.append((name, path))

    deadline = max(600, args.steps * 4)
    outputs = {}

    def run_client(name, path):
        outputs[name] = psql(db, script_path=path, timeout=deadline)

    threads = [threading.Thread(target=run_client, args=item) for item in paths]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()

    for name, _ in paths:
        output, timed_out = outputs[name]
        with open(os.path.join(workdir, name + ".out"), "w") as handle:
            handle.write(output)
        verdict.scan_session(name, output, timed_out)

    if mode == "input":
        mutants = mutated_copies(rng, good, workdir, 300)
        path = os.path.join(workdir, "mutants.sql")
        with open(path, "w") as handle:
            handle.write(mutants)
        output, timed_out = psql(db, script_path=path, timeout=600)
        with open(os.path.join(workdir, "mutants.out"), "w") as handle:
            handle.write(output)
        verdict.scan_session("mutants", output, timed_out)

    # leftovers of sessions that were cut off
    must("postgres", "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                     "WHERE datname = '%s' AND pid <> pg_backend_pid()" % db)
    time.sleep(0.5)

    inv_path = os.path.join(workdir, "invariants.sql")
    with open(inv_path, "w") as handle:
        handle.write(INVARIANTS)
    out, timed_out = psql(db, script_path=inv_path, timeout=900)
    verdict.scan_invariants("invariants", out + (" ERROR: timed out" if timed_out else ""))

    if mode != "input" and not args.no_dump:
        must("postgres", "CREATE DATABASE %s_copy" % db)
        # FUZZ_PG_DUMP: a pg_dump built without assertions.  That of PostgreSQL
        # 19.0 fails one on two casts whose target types share a name in
        # different schemas, which the schema changes here produce.
        dump = subprocess.run([os.environ.get("FUZZ_PG_DUMP", "pg_dump"), "-d", db], stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        if dump.returncode != 0:
            verdict.problems.append("pg_dump failed: %s" % dump.stderr.decode("utf-8", "replace")[-400:])
        else:
            dump_path = os.path.join(workdir, "dump.sql")
            with open(dump_path, "wb") as handle:
                handle.write(dump.stdout)
            out, timed_out = psql(db + "_copy", script_path=dump_path, timeout=900)
            restore_errors = [line.strip()[:300] for line in out.splitlines()
                              if "ERROR" in line or "FATAL" in line]
            # Two shapes PostgreSQL itself cannot restore: a table whose parents
            # came to disagree on a column default (ALTER TABLE on each parent),
            # and, before 18, one that dropped a NOT NULL its parent has
            core_limit = None
            if any("inherits conflicting default values" in line for line in restore_errors):
                core_limit = "conflicting inherited defaults"
            elif (any("violates not-null constraint" in line for line in restore_errors)
                  and "\n t\n" in psql(db, sql=NULLABLE_CHILDREN, timeout=120)[0]):
                core_limit = "a column that is nullable only in the child table"
            if core_limit:
                verdict.inconclusive = "PostgreSQL cannot restore " + core_limit
            else:
                verdict.problems.extend("restore: " + line for line in restore_errors)
            if timed_out:
                verdict.problems.append("restore did not finish")
            out, timed_out = psql(db + "_copy", script_path=inv_path, timeout=900)
            if not core_limit:
                verdict.scan_invariants("invariants after restore", out)
            for table in ([] if core_limit else CLASSES + REFTABS):
                counts = [psql(name, sql="SELECT count(*) FROM %s" % table, timeout=120)[0].strip()
                          for name in (db, db + "_copy")]
                if counts[0] != counts[1] and "ERROR" not in counts[0]:
                    verdict.problems.append("restore: %s has %s rows, was %s" % (table, counts[1], counts[0]))

    verdict.scan_log(log_offset)

    if verdict.problems:
        with open(os.path.join(workdir, "PROBLEMS.txt"), "w") as handle:
            handle.write("\n".join(verdict.problems) + "\n")
    else:
        shutil.rmtree(workdir, ignore_errors=True)
        must("postgres", "DROP DATABASE IF EXISTS %s" % db)
    must("postgres", "DROP DATABASE IF EXISTS %s_copy" % db)
    return verdict


def parse_seeds(text):
    seeds = []
    for part in text.split(","):
        if "-" in part:
            low, high = part.split("-")
            seeds.extend(range(int(low), int(high) + 1))
        else:
            seeds.append(int(part))
    return seeds


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=["input", "ddl", "soak"])
    parser.add_argument("--seeds", default="1")
    parser.add_argument("--clients", type=int, default=4)
    parser.add_argument("--steps", type=int, default=400, help="units per session")
    parser.add_argument("--minutes", type=int, default=60, help="soak duration")
    parser.add_argument("--work", default=os.path.join(TOOLING, "fuzz") if os.path.isdir(TOOLING)
                        else os.path.join(HERE, "work"),
                        help="directory for the rounds' files; the server must be able to read it")
    parser.add_argument("--no-dump", action="store_true", help="skip the dump/restore check")
    parser.add_argument("--steady", action="store_true",
                        help="soak without schema changes; then no session memory may grow at all")
    parser.add_argument("--log-statements", action="store_true",
                        help="have the server log every statement (to diagnose a failing round)")
    parser.add_argument("--stop-on-failure", action="store_true")
    parser.add_argument("--shared", action="store_true",
                        help="other fuzz runs use the server at the same time: needs "
                             "log_line_prefix = '%%m [%%p] %%d ' and backtrace_functions set "
                             "beforehand (see BACKTRACE_FUNCTIONS), which are then left alone; "
                             "not for soak, which truncates the server log")
    args = parser.parse_args()

    for variable in ("PGHOST", "PGPORT"):
        if variable not in os.environ:
            sys.exit("%s is not set: point PGHOST, PGPORT and PATH at the server under test" % variable)
    if not os.path.isfile(SERVER_LOG):
        sys.exit("set FUZZ_SERVER_LOG to the log file of the server under test (%s does not exist)" % SERVER_LOG)
    # the server writes COPY files there, and takes absolute paths only
    args.work = os.path.abspath(args.work)
    os.makedirs(args.work, exist_ok=True)
    # (another run may be doing the same at this moment)
    must("postgres", "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'fz_u') "
                     "THEN CREATE ROLE fz_u; END IF; "
                     "EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL; END $$")
    previous = must("postgres", "SHOW backtrace_functions").splitlines()[2].strip()
    if args.shared:
        if args.mode == "soak":
            sys.exit("--shared is not for soak")
        if previous != BACKTRACE_FUNCTIONS or \
                must("postgres", "SHOW log_line_prefix").splitlines()[2].strip() != "%m [%p] %d":
            sys.exit("--shared: set backtrace_functions and log_line_prefix first (see --help)")
    else:
        psql("postgres", sql="ALTER SYSTEM SET backtrace_functions = '%s'" % BACKTRACE_FUNCTIONS)
        must("postgres", "SELECT pg_reload_conf()")
        time.sleep(1)

    failed = 0
    skipped = 0
    core_races = 0
    states = collections.Counter()
    messages = collections.Counter()
    for seed in parse_seeds(args.seeds):
        started = time.time()
        verdict = run_round(args.mode, seed, args)
        states.update(verdict.states)
        messages.update(verdict.messages)
        status = "FAIL" if verdict.problems else "skip" if verdict.inconclusive else "ok"
        print("%s %s seed %d  (%.0f s, %d errors raised)" % (
            status, args.mode, seed, time.time() - started, sum(verdict.states.values())), flush=True)
        for problem in verdict.problems[:12]:
            print("    " + problem[:400], flush=True)
        if len(verdict.problems) > 12:
            print("    ... %d more" % (len(verdict.problems) - 12), flush=True)
        failed += bool(verdict.problems)
        core_races += verdict.core_races
        for note in verdict.notes:
            print("    " + note, flush=True)
        if verdict.inconclusive and not verdict.problems:
            skipped += 1
            print("    restored copy not checked: " + verdict.inconclusive, flush=True)
        if verdict.problems and args.stop_on_failure:
            break

    print("\nSQLSTATE histogram: " + ", ".join("%s=%d" % item for item in states.most_common()))
    with open(os.path.join(args.work, "messages_%s.txt" % args.mode), "w") as handle:
        for (state, message), count in messages.most_common():
            handle.write("%7d %s %s\n" % (count, state, message))
    if args.shared:
        pass
    elif previous:
        psql("postgres", sql="ALTER SYSTEM SET backtrace_functions = '%s'" % previous)
    else:
        psql("postgres", sql="ALTER SYSTEM RESET backtrace_functions")
    if not args.shared:
        must("postgres", "SELECT pg_reload_conf()")
    print("%d error(s) were PostgreSQL's own drop races (no extension frame in the backtrace)" % core_races)
    print("%d round(s) failed, %d inconclusive" % (failed, skipped))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
