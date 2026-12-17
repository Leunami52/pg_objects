# pg_objects benchmark results

PostgreSQL 18.7, optimised build, warm cache, parallel query and JIT off. 1,000,000 objects and 1,000,000 referencing rows. Times are medians of 5 runs after one warm-up run, with the variants taking turns.

`conventional` joins the hierarchy root on a bigint key that every table indexes. `probe` dereferences row by row; `auto` lets the planner choose between probing and joining.

## Following one reference (queries per second, one client)

| tables in hierarchy | conventional join | pg_objects deref | speed-up |
|---:|---:|---:|---:|
| 1 | 117,537 | 125,461 | 1.07x |
| 4 | 90,805 | 116,320 | 1.28x |
| 16 | 27,872 | 121,535 | 4.36x |
| 64 | 12,868 | 117,454 | 9.13x |

## Following 1% of the references (ms)

| tables in hierarchy | conventional join | deref, probe | deref, auto | auto vs conventional |
|---:|---:|---:|---:|---:|
| 1 | 35.6 | 8.0 | 8.0 | 4.47x |
| 4 | 43.3 | 9.4 | 8.9 | 4.85x |
| 16 | 43.3 | 13.2 | 13.2 | 3.29x |
| 64 | 42.2 | 14.6 | 14.6 | 2.89x |

## Following every reference (ms)

| tables in hierarchy | conventional join | deref, probe | deref, auto | auto vs conventional |
|---:|---:|---:|---:|---:|
| 1 | 187.5 | 880.0 | 186.1 | 1.01x |
| 4 | 166.5 | 959.7 | 189.9 | 0.88x |
| 16 | 160.1 | 1,386.6 | 173.1 | 0.92x |
| 64 | 155.9 | 1,531.0 | 169.1 | 0.92x |

## Referential integrity: inserting 200,000 referencing rows (ms)

| tables in hierarchy | no constraint | built-in foreign key | checked reference |
|---:|---:|---:|---:|
| 1 | 49 | 575 | 606 |
| 16 | 49 | not possible | 629 |

## Referential integrity: deleting 20,000 unreferenced objects (ms)

| tables in hierarchy | no constraint | built-in foreign key | checked reference |
|---:|---:|---:|---:|
| 1 | 70 | 135 | 104 |
| 16 | 78 | not possible | 112 |

## Hierarchy-wide uniqueness: inserting 200,000 rows into a child table (ms)

| no key | UNIQUE per table (not hierarchy-wide) | hierarchy key |
|---:|---:|---:|
| 53 | 408 | 1,147 |

## Storage

| | bigint key | ref |
|---|---:|---:|
| column value | 8 bytes | 12 bytes |
| btree index over 1,000,000 rows | 21.4 MB | 30.1 MB |
