-- pgrdf first-start SQL. pgrdf-pg-launcher pipes it through
-- `postgres --single` right after initdb, before the server starts, in
-- database `postgres`, as the superuser. It runs once: the launcher only
-- reaches it when the data directory holds no PG_VERSION.
--
-- EVERY STATEMENT IS ONE PHYSICAL LINE. `postgres --single` ends a command at
-- a bare newline, not at `;`.
CREATE EXTENSION IF NOT EXISTS pgrdf;

-- The console's role. The console connects as pgrdf_mcp__<PGRDF_INSTANCE>
-- (dashes become underscores) and refuses every read if it finds itself
-- connected as anything else, so this name and the image's PGRDF_INSTANCE=pgrdf
-- are one setting in two places.
--
-- READ-ONLY, and that is enforced here, not only by the console's posture:
-- the role holds no INSERT, UPDATE or DELETE on any pgRDF table, so a write
-- is refused by PostgreSQL (42501) whatever asks for it.
--
--   pg_read_all_data   pgRDF lists a role only the graphs it owns unless the
--                      role is an admin for listing (pgRDF guide, "Which
--                      graphs are listed"). This is the grant that lists every
--                      graph and adds no right to write. Without it the
--                      console shows nothing of what you load through psql.
--                      It also reads every other table in this database,
--                      the system catalogs included (measured: pg_authid, so
--                      the password verifier of a role that has one). The
--                      console's tools take SPARQL, not SQL (its maintainers'
--                      statement; not measured here), so that reach belongs
--                      to the role, not to whoever calls /mcp. Keep it in
--                      mind before adding tables of your own here.
--   USAGE / SELECT     stated outright for the pgrdf schema, so the grant the
--                      console depends on does not hang on the line above.
--   pgrdf.stats()      server-wide counters, not PUBLIC since pgRDF 0.6.41;
--                      the console's status reads them.
--   temp_file_limit    the disk guard for a query that spills to disk.
--
-- No password: the console connects on 127.0.0.1 inside the container, where
-- pg_hba trusts the caller. From outside the container this role cannot log
-- in (scram-sha-256, and it has no password).
CREATE ROLE pgrdf_mcp__pgrdf LOGIN;
GRANT pg_read_all_data TO pgrdf_mcp__pgrdf;
GRANT USAGE ON SCHEMA pgrdf TO pgrdf_mcp__pgrdf;
GRANT SELECT ON ALL TABLES IN SCHEMA pgrdf TO pgrdf_mcp__pgrdf;
GRANT EXECUTE ON FUNCTION pgrdf.stats() TO pgrdf_mcp__pgrdf;
ALTER ROLE pgrdf_mcp__pgrdf SET temp_file_limit = '4GB';
