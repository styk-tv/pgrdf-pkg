#!/usr/bin/env bash
# smoke-core.sh — the gate for the pgrdf-core image.
#
#   bash scripts/smoke-core.sh [image]        default: pgrdf-core:local
#
# What it proves:
#   the image holds PostgreSQL, pgRDF and a database, and no helper: its entry
#   point is `postgres`, and the settings it runs with are in postgresql.conf,
#   put there by the build; a plain `docker run` gives a running server that
#   nobody can log in to from outside until a password is set; a password is
#   set with PostgreSQL's own single-user mode; pgRDF is at the pinned version,
#   loads data and answers SPARQL; data survives a restart; a stop is clean;
#   and the one thing this design cannot do (start on an empty folder) fails
#   plainly.
#
# The image has no client and no shell: SQL is sent from a PostgreSQL client
# outside the container (lib/smoke.sh). Versions come from the Dockerfile's
# pins (lib/pins.sh), never from a literal kept here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/pins.sh
source "$ROOT/scripts/lib/pins.sh"

IMAGE="${1:-pgrdf-core:local}"
PREFIX="${SMOKE_PREFIX:-pgrdf-pkg-smoke}"
OWN="core"
NET="$PREFIX-core-net"
A="$PREFIX-core-a"     # a plain docker run: no arguments, no named volume
B="$PREFIX-core-b"     # a named volume with a password set on it
C="$PREFIX-core-c"     # an empty folder where the database should be
VOL="$PREFIX-core-data"
CONTAINERS="$A $B $C"
VOLUMES="$VOL"
GRAPH="http://example.org/smoke/people"
PASSWORD="smoke-$(date +%s)-pw"
DATA="/var/lib/postgresql/data"

# shellcheck source=lib/smoke.sh
source "$ROOT/scripts/lib/smoke.sh"
trap 'remove_owned' EXIT

echo "smoke: $IMAGE"
echo "expecting: PostgreSQL $PIN_POSTGRES_SERVER_VERSION · pgRDF $PIN_PGRDF_VERSION · no console · no helper"

remove_owned
docker network create --label "$SMOKE_LABEL=$OWN" "$NET" >/dev/null

# ─────────────────────────────────────────────────────────────────────────────
step "① the image: PostgreSQL is the entry point, and nothing else is in it"
cfg() { docker image inspect "$IMAGE" --format "$1"; }
got="$(cfg '{{json .Config.Entrypoint}} {{json .Config.Cmd}}')"
[ "$got" = '["/usr/lib/postgresql/18/bin/postgres"] null' ] || die "entry point and command are $got, expected the postgres program and no command"
ok "the entry point is the postgres program itself; no default arguments"
[ "$(cfg '{{.Config.User}}')" = "999:999" ] || die "the image's user is '$(cfg '{{.Config.User}}')', expected 999:999"
[ "$(cfg '{{.Config.StopSignal}}')" = "SIGINT" ] || die "the stop signal is '$(cfg '{{.Config.StopSignal}}')', expected SIGINT (PostgreSQL's fast shutdown)"
ok "it runs as uid 999 and stops on SIGINT"
got="$(cfg '{{json .Config.ExposedPorts}}')"
[ "$got" = '{"5432/tcp":{}}' ] || die "the image declares ports $got, expected 5432/tcp only"
ok "the image declares one port: 5432/tcp"
got="$(cfg '{{range .Config.Env}}{{println .}}{{end}}' | sed '/^$/d; s/=.*//' | sort | tr '\n' ' ')"
[ "$got" = "PATH PGDATA " ] || die "the image sets these variables: ${got}(expected PATH and PGDATA only)"
ok "the only settings in the environment are PATH and PGDATA"
files="$(image_files "$IMAGE")"
got="$(printf '%s\n' "$files" | grep -E '(^|/)s?bin/[^/]+$' | sort | tr '\n' ' ')"
[ "$got" = "usr/lib/postgresql/18/bin/postgres " ] || die "programs in the image: ${got}(expected the postgres program only)"
ok "one program in the image: postgres (no shell, no initdb, no psql, no launcher)"
got="$(printf '%s\n' "$files" | grep -E '^usr/lib/postgresql/18/lib/[^/]+$' | sed 's|.*/||' | sort | tr '\n' ' ')"
[ "$got" = "dict_snowball.so pgrdf.so plpgsql.so " ] || die "loadable modules in the image: $got"
ok "three loadable modules: pgRDF and the two PostgreSQL installs in every database"
got="$(printf '%s\n' "$files" | grep -E '^(usr/local/|home/|etc/pgrdf|etc/ssl)' || true)"
[ -z "$got" ] || die "the image carries files that are not PostgreSQL's or pgRDF's: $got"
ok "nothing under /usr/local, /home, /etc/pgrdf or /etc/ssl"
grep -qx "${DATA#/}/PG_VERSION" <<<"$files" || die "the image holds no database at $DATA"
ok "the database the build created is in the image ($DATA)"

# ─────────────────────────────────────────────────────────────────────────────
step "② the settings are in postgresql.conf, read by PostgreSQL itself"
[ "$(image_setting shared_preload_libraries)" = "pgrdf" ] || die "postgres -C shared_preload_libraries is not 'pgrdf'"
[ "$(image_setting listen_addresses)" = "*" ] || die "postgres -C listen_addresses is not '*'"
[ "$(image_setting unix_socket_directories)" = "/var/run/postgresql" ] || die "postgres -C unix_socket_directories is not /var/run/postgresql"
ok "postgres -C reports: pgRDF preloaded, every interface, the socket in /var/run/postgresql"

# ─────────────────────────────────────────────────────────────────────────────
step "③ a plain docker run: no arguments"
run_container "$A"
wait_ready "$A" || die "PostgreSQL did not accept connections within 60 s"
ok "PostgreSQL accepts connections"
# `docker top` needs the pid column in what it asks ps for.
top="$(docker top "$A" -eo pid,uid,args)" || die "docker top failed"
printf '%s\n' "$top" | awk 'NR > 1 { seen = 1; if ($2 != 999) bad = 1 } END { exit (seen && !bad) ? 0 : 1 }' || die "a process does not run as uid 999: $top"
printf '%s\n' "$top" | awk 'NR > 1 && $3 !~ /^(\/usr\/lib\/postgresql\/18\/bin\/postgres$|postgres:)/ { bad = 1 } END { exit bad ? 1 : 0 }' || die "a process that is not PostgreSQL runs in the container: $top"
ok "every process is PostgreSQL, running as uid 999"
got="$(listening_ports "$A")"
[ "$got" = "5432" ] || die "something in the container listens on '$got', expected 5432 only"
ok "the running container listens on 5432 and nothing else"

# ─────────────────────────────────────────────────────────────────────────────
step "④ closed to the network until a password is set"
if out="$(sql "$A" "" -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with no password: $out"; fi
case "$out" in *"no password supplied"*|*"password authentication failed"*) ok "postgres over the network, no password: refused" ;; *) die "the network login failed for an unexpected reason: $out" ;; esac
if out="$(sql "$A" "anything" -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with a guessed password: $out"; fi
ok "postgres over the network, a guessed password: refused (the role has none)"

# ─────────────────────────────────────────────────────────────────────────────
step "⑤ a password, set with PostgreSQL's single-user mode on a named volume"
docker volume create --label "$SMOKE_LABEL=$OWN" "$VOL" >/dev/null
set_password "$VOL" "$PASSWORD" || die "postgres --single on the volume failed"
run_container "$B" -v "$VOL:$DATA"
wait_ready "$B" || die "the container on the named volume did not come up"
got="$(sql "$B" "$PASSWORD" -c 'SELECT current_user')" || die "postgres could not log in over the network with the password that was set"
[ "$got" = "postgres" ] || die "unexpected answer over the network: $got"
ok "postgres logs in over the network with that password"
if out="$(sql "$B" "not-$PASSWORD" -c 'SELECT 1' 2>&1)"; then die "postgres logged in with the WRONG password: $out"; fi
ok "a wrong password is refused"
case "$(docker logs "$B" 2>&1)" in *"$PASSWORD"*) die "the password appears in the container's log" ;; esac
ok "the password is not in the container's log"

# ─────────────────────────────────────────────────────────────────────────────
step "⑥ PostgreSQL and pgRDF at the pinned versions, configured by the build"
assert_versions "$B" "$PASSWORD"
got="$(sql "$B" "$PASSWORD" -c "SELECT string_agg(name || ' from ' || source || ' ' || coalesce(sourcefile, '-'), '; ' ORDER BY name) FROM pg_settings WHERE name IN ('listen_addresses', 'shared_preload_libraries', 'unix_socket_directories')")"
want="listen_addresses from configuration file $DATA/postgresql.conf; shared_preload_libraries from configuration file $DATA/postgresql.conf; unix_socket_directories from configuration file $DATA/postgresql.conf"
[ "$got" = "$want" ] || die "the running server's settings do not come from the database's own postgresql.conf: $got"
ok "the running server takes its settings from postgresql.conf, not from a command line"
got="$(sql "$B" "$PASSWORD" -c "SELECT string_agg(rolname, ',' ORDER BY rolname) FROM pg_roles WHERE rolcanlogin")"
[ "$got" = "postgres" ] || die "roles that can log in: '$got', expected postgres only"
ok "the only role that can log in is postgres (no console role)"
got="$(sql "$B" "$PASSWORD" -c "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension")"
[ "$got" = "pgrdf,plpgsql" ] || die "unexpected extensions installed: $got"
ok "extensions installed: $got"

# ─────────────────────────────────────────────────────────────────────────────
step "⑦ pgRDF loads data and answers SPARQL"
load_sample "$B" "$PASSWORD" "$GRAPH"
ok "5 triples loaded by a client outside the container"
got="$(sql "$B" "$PASSWORD" -c "SELECT count(*) FROM pgrdf.sparql('SELECT ?name WHERE { GRAPH <$GRAPH> { ?s <http://xmlns.com/foaf/0.1/name> ?name } }')")"
[ "$got" = "2" ] || die "the SPARQL query returned $got rows, expected the 2 names"
ok "pgrdf.sparql() returns the 2 names in that graph"
assert_unicode "$B" "$PASSWORD" "$GRAPH"

# ─────────────────────────────────────────────────────────────────────────────
step "⑧ a clean stop, and the data is there on the next start"
t0="$(date +%s)"
docker stop -t 30 "$B" >/dev/null
took=$(( $(date +%s) - t0 ))
code="$(docker inspect -f '{{.State.ExitCode}}' "$B")"
[ "$code" = "0" ] || die "docker stop: PostgreSQL exited $code, expected 0"
[ "$took" -lt 20 ] || die "docker stop took $took s"
case "$(docker logs "$B" 2>&1)" in *"database system is shut down"*) ;; *) die "PostgreSQL did not log a clean shutdown" ;; esac
ok "docker stop: clean shutdown, exit 0, $took s"
docker rm "$B" >/dev/null

# ─────────────────────────────────────────────────────────────────────────────
step "⑨ arguments to docker run are PostgreSQL's own options"
run_container "$B" -v "$VOL:$DATA" -- -c max_connections=42
wait_ready "$B" || die "the second start on the same volume did not come up"
got="$(sql "$B" "$PASSWORD" -c 'SHOW max_connections')" || die "after the restart the password no longer works"
[ "$got" = "42" ] || die "max_connections is '$got' after -c max_connections=42"
ok "-c max_connections=42 on the command line took effect"
got="$(sql "$B" "$PASSWORD" -c "SELECT count(*) FROM pgrdf.sparql('SELECT ?s ?p ?o WHERE { GRAPH <$GRAPH> { ?s ?p ?o } }')")"
[ "$got" = "5" ] || die "in the new container the graph holds '$got' triples, expected 5"
ok "a new container on the same volume: the graph, its 5 triples and the password are there"

# ─────────────────────────────────────────────────────────────────────────────
step "⑩ the stated limit: an empty folder where the database should be"
# The database is part of the image. A named volume receives it; an empty
# folder mounted over it hides it. PostgreSQL must then refuse to start, not
# create something else.
docker run -d --name "$C" --label "$SMOKE_LABEL=$OWN" --tmpfs "$DATA" "$IMAGE" >/dev/null
state="$(wait_exited "$C")"
[ "$state" = "exited" ] || die "a container whose database folder is empty is still $state"
[ "$(docker inspect -f '{{.State.ExitCode}}' "$C")" != "0" ] || die "the start on an empty folder exited 0"
case "$(docker logs "$C" 2>&1)" in *"$DATA/postgresql.conf"*) ;; *) die "the refusal does not name the missing configuration file" ;; esac
ok "PostgreSQL refuses to start and names the missing $DATA/postgresql.conf"

# ─────────────────────────────────────────────────────────────────────────────
step "⑪ no health check to pretend with"
got="$(cfg '{{json .Config.Healthcheck}}')"
[ "$got" = "null" ] || die "the image declares a health check ($got) but carries no program that could run one"
ok "the image declares no health check (it carries no client to run one)"

printf '\nsmoke-core: PASS (%d checks) — %s\n' "$n" "$IMAGE"
