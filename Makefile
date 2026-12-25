MODULE_big = pg_objects
OBJS = src/ref.o src/classinfo.o src/deref.o src/util.o src/ri.o src/rewrite.o
EXTENSION = pg_objects
DATA = pg_objects--1.1.sql pg_objects--1.0--1.1.sql
PGFILEDESC = "pg_objects - object identity and references for table inheritance"

REGRESS = identity deref reference hkey cache planner review hardening review2
REGRESS_OPTS = --inputdir=test --outputdir=test

ISOLATION = ref_ri hkey_unique ref_ddl ddl_snapshot rename_race stale_referrers attach_window
ISOLATION_OPTS = --inputdir=test --outputdir=test

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
