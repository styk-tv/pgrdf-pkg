-- pgrdf-core first-start SQL. pgrdf-pg-launcher pipes it through
-- `postgres --single` right after initdb, before the server starts, in
-- database `postgres`, as the superuser. It runs once: the launcher only
-- reaches it when the data directory holds no PG_VERSION.
--
-- EVERY STATEMENT IS ONE PHYSICAL LINE. `postgres --single` ends a command at
-- a bare newline, not at `;`.
CREATE EXTENSION IF NOT EXISTS pgrdf;
