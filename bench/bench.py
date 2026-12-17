#!/usr/bin/env python3
"""
Benchmarks for pg_objects.  Run against an optimised (non-assert) server
that has the extension installed:

    python3 bench/bench.py [--quick]

psql and pgbench are taken from the PATH and the server from the usual PG*
environment variables (the connecting role must be a superuser).

Writes bench/results.json and prints a Markdown report (bench/RESULTS.md).

Each hierarchy is built twice from the same data:

  conventional   party(id bigint, ...) with one index on id per table, and
                 orders.customer_id bigint.  This is how inheritance is used
                 without pg_objects: no foreign key is possible, and a join
                 against the hierarchy probes every table's index.
  pg_objects     the hierarchy is a class, orders.customer is a ref.
"""
import json
import os
import re
import statistics
import subprocess
import sys

BENCH = os.path.dirname(os.path.abspath(__file__))
# The development workspace keeps a private toolchain next to the project;
# it is used when present.
TOOLING = os.path.join(os.path.dirname(os.path.dirname(BENCH)), ".tooling")
if os.path.isdir(os.path.join(TOOLING, "pg-rel", "bin")):
    PGBIN = os.path.join(TOOLING, "pg-rel", "bin")
    ENV = dict(os.environ, PGHOST=os.path.join(TOOLING, "run"), PGPORT="54330",
               PGUSER="postgres")
else:
    PGBIN = ""                                      # from the PATH
    ENV = dict(os.environ)
QUICK = "--quick" in sys.argv
N = 200_000 if QUICK else 1_000_000          # objects, and orders
WIDTHS = [1, 4, 16] if QUICK else [1, 4, 16, 64]
REPEAT = 5
DB = "objbench"


def psql(sql, db=DB, check=True):
    r = subprocess.run([os.path.join(PGBIN, "psql"), "-X", "-q", "-v", "ON_ERROR_STOP=1",
                        "-d", db, "-At"], input=sql, capture_output=True, text=True, env=ENV)
    if check and r.returncode != 0:
        raise RuntimeError(r.stderr + "\n--- while running ---\n" + sql[:2000])
    return r.stdout


def timed(sql, setup="", repeat=REPEAT):
    """Median wall time in ms of one statement, as reported by psql \\timing."""
    script = "SET search_path = public, objects;\n" + setup + "\n\\timing on\n" + (sql.strip() + "\n") * repeat
    out = psql(script)
    times = [float(m) for m in re.findall(r"^Time: ([0-9.]+) ms", out, re.M)]
    return round(statistics.median(times[-repeat:]), 2)


def timed_interleaved(variants):
    """
    Median ms per variant, {name: (sql, setup)}.  Variants take turns so that
    drift in machine state affects all of them alike; the first round only
    warms up.
    """
    samples = {name: [] for name in variants}
    for round_no in range(REPEAT + 1):
        for name, (sql, setup) in variants.items():
            # twice per session, keeping the second: the first execution in a
            # new session also pays for loading catalog caches
            ms = timed(sql.strip() + "\n" + sql, setup=setup, repeat=1)
            if round_no > 0:
                samples[name].append(ms)
    return {name: round(statistics.median(v), 2) for name, v in samples.items()}


def pgbench(sql, seconds=5, clients=1):
    """Transactions per second of a single-statement script, prepared protocol."""
    path = os.path.join(BENCH, ".script.sql")
    with open(path, "w") as f:
        f.write(sql.strip() + "\n")
    r = subprocess.run([os.path.join(PGBIN, "pgbench"), "-n", "-M", "prepared", "-T", str(seconds),
                        "-c", str(clients), "-j", str(clients), "-f", path, DB],
                       capture_output=True, text=True, env=ENV)
    os.remove(path)
    if r.returncode != 0:
        raise RuntimeError(r.stderr)
    m = re.search(r"tps = ([0-9.]+)", r.stdout)
    return round(float(m.group(1)))


def build_hierarchy(width):
    """A root with width-1 children holding N objects in total, plus N orders."""
    per = N // width
    sql = ["SET search_path = public, objects;",
           "DROP TABLE IF EXISTS orders, party CASCADE;",
           "CREATE TABLE party (self ref, id bigint, name text, city text);"]
    tables = ["party"] + [f"party_{i}" for i in range(1, width)]
    for t in tables[1:]:
        sql.append(f"CREATE TABLE {t} (extra int) INHERITS (party);")
    sql.append("CREATE SEQUENCE IF NOT EXISTS party_ids; ALTER SEQUENCE party_ids RESTART;")
    for t in tables:
        sql.append(f"INSERT INTO {t} (id, name, city) SELECT nextval('party_ids'), 'name' || g, 'city' || (g % 1000) "
                   f"FROM generate_series(1, {per}) g;")
        sql.append(f"CREATE UNIQUE INDEX ON {t} (id);")
    sql.append("SELECT create_class('party');")
    # orders reference random objects; both key forms are stored side by side
    sql.append(f"""
        CREATE TABLE orders AS
        SELECT row_number() OVER () AS id, p.self AS customer, p.id AS customer_id, (random() * 100)::int AS qty
        FROM (SELECT self, id FROM party ORDER BY random()) p;
        ALTER TABLE orders ADD PRIMARY KEY (id);
        VACUUM ANALYZE;""")
    psql("\n".join(sql))


def bench_navigation(results):
    for width in WIDTHS:
        build_hierarchy(width)
        row = {"width": width}
        total = int(psql("SELECT count(*) FROM orders;"))

        # one object, by primary key of the referencing row
        conv = f"\\set id random(1, {total})\nSELECT p.name FROM orders o JOIN party p ON p.id = o.customer_id WHERE o.id = :id;"
        deref = f"\\set id random(1, {total})\nSELECT (o.customer::party).name FROM orders o WHERE o.id = :id;"
        pgbench(conv, seconds=2)
        pgbench(deref, seconds=2)
        row["point_conventional_tps"] = round(statistics.median([pgbench(conv) for _ in range(3)]))
        row["point_deref_tps"] = round(statistics.median([pgbench(deref) for _ in range(3)]))

        # 1% of the orders, and all of them
        for label, cond in (("range", f"WHERE o.id <= {total // 100}"), ("bulk", "")):
            t = timed_interleaved({
                "conventional": (f"SELECT count(p.name) FROM orders o LEFT JOIN party p ON p.id = o.customer_id {cond};", ""),
                "deref_probe": (f"SELECT count((o.customer::party).name) FROM orders o {cond};",
                                "SET pg_objects.deref_join = off;"),
                "deref_auto": (f"SELECT count((o.customer::party).name) FROM orders o {cond};", ""),
            })
            for name, ms in t.items():
                row[f"{label}_{name}_ms"] = ms
        results["navigation"].append(row)
        print(json.dumps(row), flush=True)

    # storage, measured on the last (widest) hierarchy
    sizes = psql("""
        SELECT pg_column_size(customer), pg_column_size(customer_id) FROM orders LIMIT 1;
        CREATE INDEX orders_by_ref ON orders (customer);
        CREATE INDEX orders_by_id ON orders (customer_id);
        SELECT pg_relation_size('orders_by_ref'), pg_relation_size('orders_by_id');
        DROP INDEX orders_by_ref, orders_by_id;""").split()
    results["storage"] = {"ref_bytes": int(sizes[0].split("|")[0]), "bigint_bytes": int(sizes[0].split("|")[1]),
                          "index_on_ref_bytes": int(sizes[1].split("|")[0]),
                          "index_on_bigint_bytes": int(sizes[1].split("|")[1]), "rows": N}


def bench_integrity(results):
    """Cost of enforcing that a referenced object exists."""
    m = N // 5
    out = {"rows": m}
    for width in (1, 16):
        build_hierarchy(width)
        variants = {
            "none": "CREATE TABLE o2 (id bigint, customer ref, customer_id bigint);",
            "checked_ref": "CREATE TABLE o2 (id bigint, customer ref, customer_id bigint);"
                           "SELECT reference('o2', 'customer', 'party', index => false);",
        }
        if width == 1:
            # only possible when the hierarchy is a single table
            variants["builtin_fk"] = ("CREATE TABLE o2 (id bigint, customer ref, "
                                      "customer_id bigint REFERENCES party (id));")
        samples = {name: [] for name in variants}
        for round_no in range(REPEAT + 1):
            for name, ddl in variants.items():
                psql("SET search_path = public, objects; DROP TABLE IF EXISTS o2; " + ddl)
                ms = timed(f"INSERT INTO o2 SELECT id, customer, customer_id FROM orders WHERE id <= {m};", repeat=1)
                if round_no > 0:
                    samples[name].append(ms)
        for name in variants:
            out[f"insert_w{width}_{name}_ms"] = round(statistics.median(samples[name]), 2)

        # deleting unreferenced objects: the price of the guard on the referenced side
        for name, ddl in variants.items():
            # the referencing table is full, but nothing in it points at the victims
            psql("SET search_path = public, objects; DROP TABLE IF EXISTS o2 CASCADE; " + ddl +
                 f"INSERT INTO o2 SELECT id, customer, customer_id FROM orders WHERE customer_id > {m // 10};"
                 "CREATE INDEX ON o2 (customer); CREATE INDEX ON o2 (customer_id); ANALYZE o2;")
            psql("SET search_path = public, objects; DROP TABLE IF EXISTS victims;"
                 f"CREATE TABLE victims AS SELECT self, id FROM party ORDER BY id LIMIT {m // 10};")
            script = ("SET search_path = public, objects;\nBEGIN;\n\\timing on\n"
                      "DELETE FROM party p USING victims v WHERE p.id = v.id;\n\\timing off\nROLLBACK;")
            t = []
            for round_no in range(REPEAT + 1):      # the first round warms up
                x = float(re.findall(r"^Time: ([0-9.]+) ms", psql(script), re.M)[0])
                if round_no > 0:
                    t.append(x)
            out[f"delete_w{width}_{name}_ms"] = round(statistics.median(t), 2)
        psql("DROP TABLE IF EXISTS o2 CASCADE; DROP TABLE IF EXISTS victims;")
    results["integrity"] = out
    print(json.dumps(out), flush=True)


def bench_hkey(results):
    """Cost of a key that is unique across the hierarchy."""
    m = N // 5
    out = {"rows": m}
    variants = {
        "no_key": "",
        "per_table_unique": "ALTER TABLE acct ADD UNIQUE (email); ALTER TABLE acct_a ADD UNIQUE (email);",
        "hierarchy_key": "SELECT create_key('acct', 'email');",
    }
    samples = {name: [] for name in variants}
    for round_no in range(REPEAT + 1):
        for name, ddl in variants.items():
            psql("SET search_path = public, objects; DROP TABLE IF EXISTS acct CASCADE;"
                 "CREATE TABLE acct (email text, label text); CREATE TABLE acct_a () INHERITS (acct);" + ddl)
            ms = timed(f"INSERT INTO acct_a SELECT 'user' || g || '@example.org', 'x' FROM generate_series(1, {m}) g;",
                       repeat=1)
            if round_no > 0:
                samples[name].append(ms)
    for name in variants:
        out[f"insert_{name}_ms"] = round(statistics.median(samples[name]), 2)
    psql("DROP TABLE IF EXISTS acct CASCADE;")
    results["hierarchy_key"] = out
    print(json.dumps(out), flush=True)


def report(results):
    nav = results["navigation"]
    L = []
    L.append("# pg_objects benchmark results\n")
    L.append(f"PostgreSQL {results['pg_version']}, optimised build, warm cache, parallel query and JIT off. "
             f"{results['n']:,} objects and {results['n']:,} referencing rows. "
             f"Times are medians of {REPEAT} runs after one warm-up run, with the variants taking turns.\n")
    L.append("`conventional` joins the hierarchy root on a bigint key that every table indexes. "
             "`probe` dereferences row by row; `auto` lets the planner choose between probing and joining.\n")
    L.append("## Following one reference (queries per second, one client)\n")
    L.append("| tables in hierarchy | conventional join | pg_objects deref | speed-up |")
    L.append("|---:|---:|---:|---:|")
    for r in nav:
        L.append(f"| {r['width']} | {r['point_conventional_tps']:,} | {r['point_deref_tps']:,} | "
                 f"{r['point_deref_tps'] / r['point_conventional_tps']:.2f}x |")
    for label, title in (("range", "Following 1% of the references (ms)"), ("bulk", "Following every reference (ms)")):
        L.append(f"\n## {title}\n")
        L.append("| tables in hierarchy | conventional join | deref, probe | deref, auto | auto vs conventional |")
        L.append("|---:|---:|---:|---:|---:|")
        for r in nav:
            c, p, a = r[f"{label}_conventional_ms"], r[f"{label}_deref_probe_ms"], r[f"{label}_deref_auto_ms"]
            L.append(f"| {r['width']} | {c:,.1f} | {p:,.1f} | {a:,.1f} | {c / a:.2f}x |")
    i = results["integrity"]
    L.append(f"\n## Referential integrity: inserting {i['rows']:,} referencing rows (ms)\n")
    L.append("| tables in hierarchy | no constraint | built-in foreign key | checked reference |")
    L.append("|---:|---:|---:|---:|")
    L.append(f"| 1 | {i['insert_w1_none_ms']:,.0f} | {i['insert_w1_builtin_fk_ms']:,.0f} | {i['insert_w1_checked_ref_ms']:,.0f} |")
    L.append(f"| 16 | {i['insert_w16_none_ms']:,.0f} | not possible | {i['insert_w16_checked_ref_ms']:,.0f} |")
    L.append(f"\n## Referential integrity: deleting {i['rows'] // 10:,} unreferenced objects (ms)\n")
    L.append("| tables in hierarchy | no constraint | built-in foreign key | checked reference |")
    L.append("|---:|---:|---:|---:|")
    L.append(f"| 1 | {i['delete_w1_none_ms']:,.0f} | {i['delete_w1_builtin_fk_ms']:,.0f} | {i['delete_w1_checked_ref_ms']:,.0f} |")
    L.append(f"| 16 | {i['delete_w16_none_ms']:,.0f} | not possible | {i['delete_w16_checked_ref_ms']:,.0f} |")
    h = results["hierarchy_key"]
    L.append(f"\n## Hierarchy-wide uniqueness: inserting {h['rows']:,} rows into a child table (ms)\n")
    L.append("| no key | UNIQUE per table (not hierarchy-wide) | hierarchy key |")
    L.append("|---:|---:|---:|")
    L.append(f"| {h['insert_no_key_ms']:,.0f} | {h['insert_per_table_unique_ms']:,.0f} | {h['insert_hierarchy_key_ms']:,.0f} |")
    s = results["storage"]
    L.append("\n## Storage\n")
    L.append("| | bigint key | ref |")
    L.append("|---|---:|---:|")
    L.append(f"| column value | {s['bigint_bytes']} bytes | {s['ref_bytes']} bytes |")
    L.append(f"| btree index over {s['rows']:,} rows | {s['index_on_bigint_bytes'] / 2**20:.1f} MB | "
             f"{s['index_on_ref_bytes'] / 2**20:.1f} MB |")
    return "\n".join(L) + "\n"


def main():
    psql(f"DROP DATABASE IF EXISTS {DB};", db="postgres")
    psql(f"CREATE DATABASE {DB};", db="postgres")
    psql("CREATE EXTENSION pg_objects;")
    # load the library at connection start so that every session plans alike
    psql(f"ALTER DATABASE {DB} SET session_preload_libraries = 'pg_objects';")
    results = {"pg_version": psql("SHOW server_version;").strip(), "n": N, "navigation": []}
    bench_navigation(results)
    bench_integrity(results)
    bench_hkey(results)
    with open(os.path.join(BENCH, "results.json"), "w") as f:
        json.dump(results, f, indent=1)
    text = report(results)
    with open(os.path.join(BENCH, "RESULTS.md"), "w") as f:
        f.write(text)
    print(text)
    psql(f"DROP DATABASE {DB};", db="postgres")


if __name__ == "__main__":
    main()
