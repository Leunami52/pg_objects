#!/usr/bin/env python3
"""Random triggers against hierarchy keys.

Each round makes a keyed hierarchy of three tables with one to three random
triggers of the user's own (before and after, row and statement, nested,
deferred, some swallowing errors), and functions that are called from
RETURNING and change the tables again.  It then runs random statements.  They
may succeed or be refused; after each one the key registry must hold exactly
the keys of the rows.

    keys.py --seeds 1-8 --rounds 300

runs one stream per seed in parallel, each in a database of its own (fzk_<seed>),
on the server the usual PG* variables name.  Exits with 1 if any registry
differed from its tables, or the server failed.
"""
import argparse
import concurrent.futures
import random
import re
import subprocess
import sys

KEYS = ["NULL", "'A'", "'B'", "'C'", "'D'", "'a'", "'b'"]
CHECK = """SELECT 'DIFFERS seed {seed} round {rnd} statement {step}' WHERE EXISTS (
 (SELECT k, tableoid::regclass FROM t WHERE k IS NOT NULL EXCEPT ALL SELECT k, holder FROM t_k_hkey) UNION ALL
 (SELECT k, holder FROM t_k_hkey EXCEPT ALL SELECT k, tableoid::regclass FROM t));"""
SCHEMA = """DROP TABLE IF EXISTS t, c, d CASCADE;
CREATE TABLE t (id int, k text, st text); CREATE TABLE c () INHERITS (t); CREATE TABLE d () INHERITS (c);
\\o /dev/null
SELECT create_key('t', 'k');
\\o"""
FEW_ROWS = "(SELECT count(*) FROM t) < 60"      # triggers that feed each other must end
SERVER_FAILURE = re.compile(r"server closed the connection|connection to server|ERROR:\s+(XX|58)|SPI_|cache lookup")


class Generator:
    """Random SQL.  `row` is the trigger's row variable in scope, if any."""

    def __init__(self, seed):
        self.rng = random.Random(seed)

    def number(self):
        return str(self.rng.randint(1, 4))

    def key(self, row=None):
        options = list(KEYS)
        if row:
            options += [row + ".k", "lower(%s.k)" % row, row + ".k || 'x'"]
        return self.rng.choice(options)

    def condition(self, row=None):
        options = ["id = " + self.number(), "k = " + self.rng.choice(KEYS[1:]), "id > " + self.number(), "true"]
        if row:
            options += ["id = %s.id" % row] * 5
        return self.rng.choice(options)

    def insert(self, row):
        ident = self.rng.choice([self.number()] + ([row + ".id"] if row else []))
        return "INSERT INTO %s (id, k) VALUES (%s, %s)" % (self.rng.choice("tcd"), ident, self.key(row))

    def update(self, row):
        change = self.rng.choice(["k = " + self.key(row), "k = " + self.key(row), "st = 'z'", "k = k || 'q'",
                                  "k = upper(k)", "k = NULL", "id = id + 1"])
        return "UPDATE %s SET %s WHERE %s" % (self.target(), change, self.condition(row))

    def target(self):
        return self.rng.choice(["t", "t", "c", "ONLY t", "d"])

    def merge(self):
        return ("MERGE INTO t USING (VALUES (%s, %s), (9, %s)) v (i, kk) ON v.i = t.id WHEN MATCHED THEN %s "
                "WHEN NOT MATCHED THEN INSERT (id, k) VALUES (v.i, v.kk)" % (
                    self.number(), self.key(), self.key(), self.rng.choice(["UPDATE SET k = v.kk", "DELETE"])))

    def nested(self, row=None):
        """A statement for the body of a trigger or function."""
        pick = self.rng.random()
        if pick < 0.3:
            return self.insert(row)
        if pick < 0.7:
            return self.update(row)
        if pick < 0.9:
            return "DELETE FROM %s WHERE %s" % (self.target(), self.condition(row))
        return "INSERT INTO c (id, k) SELECT id, k || 'm' FROM t WHERE %s" % self.condition(row)

    def statement(self):
        """A statement of the session's own."""
        pick = self.rng.random()
        if pick < 0.08:
            return "TRUNCATE " + self.rng.choice(["t", "ONLY t", "c", "c, d"])
        if pick < 0.16:
            return self.merge()
        plain = self.nested()
        pick = self.rng.random()
        if pick < 0.25:
            return "WITH w AS (%s RETURNING *) %s" % (plain, self.rng.choice([
                "INSERT INTO d (id, k) SELECT id, k FROM w", "SELECT f1(id, k) FROM w", "SELECT f2(id, k) FROM w",
                "DELETE FROM c WHERE k IN (SELECT k FROM w)"]))
        if pick < 0.45:
            return plain + " RETURNING " + self.rng.choice(["f1(id, k)", "f2(id, k)"])
        return plain

    def body(self, row):
        parts = []
        for _ in range(self.rng.randint(1, 2)):
            statement = self.nested(row) + ";"
            if self.rng.random() < 0.35:
                failure = " RAISE 'undone';" if self.rng.random() < 0.2 else ""
                statement = "BEGIN %s%s EXCEPTION WHEN OTHERS THEN NULL; END;" % (statement, failure)
            parts.append(statement)
        return " ".join(parts)

    def trigger(self, number):
        rng = self.rng
        event = rng.choice(["INSERT", "UPDATE", "INSERT OR UPDATE", "DELETE"])
        when = rng.choice(["BEFORE", "AFTER", "AFTER"])
        level = rng.choice(["ROW", "ROW", "ROW", "STATEMENT"])
        row = None if level == "STATEMENT" else "OLD" if event == "DELETE" else "NEW"
        result = "RETURN NULL;"
        if when == "BEFORE" and row and rng.random() > 0.1:
            result = "RETURN %s;" % row
            if row == "NEW" and rng.random() < 0.5:
                result = "NEW.k := lower(NEW.k); " + result
        yield ("CREATE OR REPLACE FUNCTION tf%d() RETURNS trigger LANGUAGE plpgsql AS $b$ BEGIN "
               "IF pg_trigger_depth() < %d AND %s AND random() < 0.8 THEN %s END IF; %s END $b$;" % (
                   number, rng.choice([2, 2, 3]), FEW_ROWS, self.body(row), result))
        yield "CREATE TRIGGER %s%d %s %s ON %s FOR EACH %s EXECUTE FUNCTION tf%d();" % (
            rng.choice(["a_", "z_"]), number, when, event, rng.choice("tcd"), level, number)

    def round(self, seed, rnd):
        yield SCHEMA
        for name in ("f1", "f2"):
            yield ("CREATE OR REPLACE FUNCTION %s(i int, kk text) RETURNS int LANGUAGE plpgsql VOLATILE AS $b$ "
                   "DECLARE r record; BEGIN SELECT i AS id, kk AS k INTO r; %s RETURN 1; END $b$;" % (name, self.body("r")))
        for number in range(self.rng.randint(1, 3)):
            yield from self.trigger(number)
        if self.rng.random() < 0.25:
            yield ("CREATE OR REPLACE FUNCTION tr() RETURNS trigger LANGUAGE plpgsql AS "
                   "$b$ BEGIN %s RETURN NULL; END $b$;" % self.body(None))
            yield "CREATE TRIGGER %s_trunc AFTER TRUNCATE ON t EXECUTE FUNCTION tr();" % self.rng.choice("az")
        if self.rng.random() < 0.25:
            yield ("CREATE OR REPLACE FUNCTION tfd() RETURNS trigger LANGUAGE plpgsql AS $b$ BEGIN "
                   "IF random() < 0.2 AND %s THEN %s END IF; RETURN NULL; END $b$;" % (FEW_ROWS, self.body("NEW")))
            yield ("CREATE CONSTRAINT TRIGGER a_deferred AFTER INSERT OR UPDATE ON c DEFERRABLE INITIALLY DEFERRED "
                   "FOR EACH ROW WHEN (length(NEW.k) < 2 AND NEW.id < 4) EXECUTE FUNCTION tfd();")
        yield "INSERT INTO t (id, k) VALUES (1, 'A'), (2, 'B'); INSERT INTO c (id, k) VALUES (3, 'C');"
        for step in range(self.rng.randint(4, 9)):
            unit = self.statement()
            if self.rng.random() < 0.2:
                unit = "BEGIN%s; %s; SAVEPOINT s; %s; ROLLBACK TO s; %s; COMMIT" % (
                    self.rng.choice(["", " ISOLATION LEVEL REPEATABLE READ"]), self.statement(), self.statement(), unit)
            yield "\\o /dev/null\n%s;\n\\o" % unit
            yield CHECK.format(seed=seed, rnd=rnd, step=step)


def run_stream(seed, rounds):
    """Returns (seed, number of checks, what went wrong)."""
    database = "fzk_%d" % seed
    generator = Generator(seed)
    script = ["\\set VERBOSITY verbose", "\\set SHOW_CONTEXT never",
              "SET client_min_messages = warning; SET statement_timeout = '5s'; SELECT setseed(%s);" % (1.0 / (seed + 1))]
    for rnd in range(rounds):
        script.extend(generator.round(seed, rnd))
    script.append("SELECT 'COMPLETE';")
    for command in ("DROP DATABASE IF EXISTS " + database, "CREATE DATABASE " + database):
        subprocess.run(["psql", "-Xqd", "postgres", "-c", command], check=True, stderr=subprocess.DEVNULL)
    subprocess.run(["psql", "-Xqd", database, "-c", "CREATE EXTENSION IF NOT EXISTS pg_objects",
                    "-c", "ALTER DATABASE %s SET search_path = public, objects" % database],
                   check=True, stderr=subprocess.DEVNULL)
    done = subprocess.run(["psql", "-XAtqd", database], input="\n".join(script), text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
    lines = done.stdout.splitlines()
    problems = [line for line in lines if line.startswith("DIFFERS") or SERVER_FAILURE.search(line)]
    if "COMPLETE" not in lines:
        problems.append("the stream of seed %d did not finish" % seed)
    if not problems:
        subprocess.run(["psql", "-Xqd", "postgres", "-c", "DROP DATABASE " + database], check=True)
    refused = sum("is not in \"t_k_hkey\"" in line for line in lines)
    return seed, sum(line.startswith("SELECT 'DIFFERS") for line in script), refused, problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seeds", default="1-4", help="first-last")
    parser.add_argument("--rounds", type=int, default=300, help="per seed")
    args = parser.parse_args()
    first, _, last = args.seeds.partition("-")
    seeds = range(int(first), int(last or first) + 1)
    failed = False
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(seeds)) as pool:
        for seed, checks, refused, problems in pool.map(lambda seed: run_stream(seed, args.rounds), seeds):
            print("seed %d: %d rounds, %d checks, %d statements refused for a missing key%s" % (
                seed, args.rounds, checks, refused, ", FAILED" if problems else ""))
            for problem in problems[:10]:
                print("    " + problem)
            failed = failed or bool(problems)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
