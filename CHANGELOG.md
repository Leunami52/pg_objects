# Changelog

## 1.0.0 — unreleased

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
