#!/usr/bin/env bash
# smoke-core.sh — the gate for the pgrdf-core image.
#
#   bash scripts/smoke-core.sh [image]        default: pgrdf-core:local
#
# What it proves, on RUNNING containers:
#   a plain `docker run` gives PostgreSQL with pgRDF at the pinned versions;
#   pgRDF loads data and answers SPARQL; the image carries no console and no
#   MCP, and listens on 5432 only; nothing runs as root; nobody can log in
#   from outside the container until a password is supplied; each access
#   setting does what it says; data survives a restart; a stop is clean.
#
# Versions come from the Dockerfile's pins (lib/pins.sh), never from a literal
# kept here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/pins.sh
source "$ROOT/scripts/lib/pins.sh"

IMAGE="${1:-pgrdf-core:local}"
PREFIX="${SMOKE_PREFIX:-pgrdf-pkg-smoke}"
OWN="core"
NET="$PREFIX-core-net"
A="$PREFIX-core-a"     # no settings at all
B="$PREFIX-core-b"     # a password supplied, data on a named volume
C="$PREFIX-core-c"     # POSTGRES_HOST_AUTH_METHOD=reject
D="$PREFIX-core-d"     # POSTGRES_HOST_AUTH_METHOD=trust
E="$PREFIX-core-e"     # a mistyped setting, which must stop the first start
VOL="$PREFIX-core-data"
CONTAINERS="$A $B $C $D $E"
VOLUMES="$VOL"
GRAPH="http://example.org/smoke/people"
PASSWORD="smoke-$(date +%s)-pw"

# shellcheck source=lib/smoke.sh
source "$ROOT/scripts/lib/smoke.sh"
trap 'remove_owned' EXIT

echo "smoke: $IMAGE"
echo "expecting: PostgreSQL $PIN_POSTGRES_SERVER_VERSION · pgRDF $PIN_PGRDF_VERSION · no console"

remove_owned
docker network create --label "$SMOKE_LABEL=$OWN" "$NET" >/dev/null

# ─────────────────────────────────────────────────────────────────────────────
step "① a plain docker run: no settings"
run_container "$A"
wait_ready "$A" || die "PostgreSQL did not accept connections within 60 s"
ok "PostgreSQL accepts connections"

# ─────────────────────────────────────────────────────────────────────────────
step "② PostgreSQL and pgRDF at the pinned versions, pgRDF preloaded"
assert_versions "$A"

# ─────────────────────────────────────────────────────────────────────────────
step "③ pgRDF loads data and answers SPARQL"
load_sample "$A" "$GRAPH"
ok "5 triples loaded through the image's own psql"
got="$(psql_in "$A" -c "SELECT count(*) FROM pgrdf.sparql('SELECT ?name WHERE { GRAPH <$GRAPH> { ?s <http://xmlns.com/foaf/0.1/name> ?name } }')")"
[ "$got" = "2" ] || die "the SPARQL query returned $got rows, expected the 2 names"
ok "pgrdf.sparql() returns the 2 names in that graph"

# ─────────────────────────────────────────────────────────────────────────────
step "④ core means core: no console, no MCP, one port"
docker run --rm --entrypoint /bin/sh "$IMAGE" -c '
  for f in /usr/local/bin/pgrdf-console /usr/local/bin/pgrdf-supervisor /home/nonroot /etc/ssl/certs/ca-certificates.crt; do
    [ -e "$f" ] && { echo "FOUND $f"; exit 1; }
  done
  exit 0' || die "the image carries a file that belongs to the console"
ok "no console binary, no supervisor, no console home, no CA bundle"
got="$(docker image inspect "$IMAGE" --format '{{json .Config.ExposedPorts}}')"
[ "$got" = '{"5432/tcp":{}}' ] || die "the image declares ports $got, expected 5432/tcp only"
ok "the image declares one port: 5432/tcp"
got="$(listening_ports "$A")"
[ "$got" = "5432" ] || die "something in the container listens on '$got', expected 5432 only"
ok "the running container listens on 5432 and nothing else"
got="$(docker image inspect "$IMAGE" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E '^(CONSOLE_|PGRDF_POSTURE=|PGRDF_INSTANCE=|PGRDF_DOOR=|HOST=|PORT=)' || true)"
[ -z "$got" ] || die "the image carries console settings: $got"
ok "the image carries no console setting"
got="$(psql_in "$A" -c "SELECT string_agg(rolname, ',' ORDER BY rolname) FROM pg_roles WHERE rolcanlogin")"
[ "$got" = "postgres" ] || die "roles that can log in: '$got', expected postgres only"
ok "the only role that can log in is postgres (no console role)"
got="$(psql_in "$A" -c "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension")"
[ "$got" = "pgrdf,plpgsql" ] || die "unexpected extensions installed: $got"
ok "extensions installed: $got"

# ─────────────────────────────────────────────────────────────────────────────
step "⑤ nothing runs as root"
# `docker top` needs the pid column in what it asks ps for.
top="$(docker top "$A" -eo pid,uid,args)" || die "docker top failed"
printf '%s\n' "$top" | awk 'NR > 1 { seen = 1; if ($2 != 999) bad = 1 } END { exit (seen && !bad) ? 0 : 1 }' || die "a process does not run as uid 999: $top"
printf '%s\n' "$top" | awk 'NR > 1 && $3 ~ /bin\/postgres$/ { found = 1 } END { exit found ? 0 : 1 }' || die "no postgres process found: $top"
ok "every process is PostgreSQL, running as uid 999"

# ─────────────────────────────────────────────────────────────────────────────
step "⑥ closed to the network until a password is supplied"
if out="$(psql_remote "$A" "" -U postgres -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with no password: $out"; fi
case "$out" in *"no password supplied"*|*"password authentication failed"*) ok "postgres over the network, no password: refused" ;; *) die "the network login failed for an unexpected reason: $out" ;; esac
if out="$(psql_remote "$A" "anything" -U postgres -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with a guessed password: $out"; fi
ok "postgres over the network, a guessed password: refused (the role has none)"
log="$(docker logs "$A" 2>&1)"
case "$log" in *"nobody can log in from outside the container yet"*) ok "the container's log says so, and how to set a password" ;; *) die "the log does not say that network logins are closed" ;; esac

# ─────────────────────────────────────────────────────────────────────────────
step "⑦ POSTGRES_PASSWORD at first start opens it, with that password"
docker volume create --label "$SMOKE_LABEL=$OWN" "$VOL" >/dev/null
run_container "$B" -e POSTGRES_PASSWORD="$PASSWORD" -v "$VOL:/var/lib/postgresql/data"
wait_ready "$B" || die "the container with a password and a volume did not come up"
got="$(psql_remote "$B" "$PASSWORD" -U postgres -c 'SELECT current_user')" || die "postgres could not log in over the network with the supplied password"
[ "$got" = "postgres" ] || die "unexpected answer over the network: $got"
ok "postgres logs in over the network with the supplied password"
if out="$(psql_remote "$B" "not-$PASSWORD" -U postgres -c 'SELECT 1' 2>&1)"; then die "postgres logged in with the WRONG password: $out"; fi
ok "a wrong password is refused"
log="$(docker logs "$B" 2>&1)"
case "$log" in *"the postgres role has the one supplied in POSTGRES_PASSWORD"*) ;; *) die "the log does not say a password was set" ;; esac
case "$log" in *"$PASSWORD"*) die "the password appears in the container's log" ;; esac
ok "the log says a password was set, and does not print it"

# ─────────────────────────────────────────────────────────────────────────────
step "⑧ a clean stop, and the data is there on the next start"
load_sample "$B" "$GRAPH"
t0="$(date +%s)"
docker stop -t 30 "$B" >/dev/null
took=$(( $(date +%s) - t0 ))
code="$(docker inspect -f '{{.State.ExitCode}}' "$B")"
[ "$code" = "0" ] || die "docker stop: PostgreSQL exited $code, expected 0"
[ "$took" -lt 20 ] || die "docker stop took $took s"
case "$(docker logs "$B" 2>&1)" in *"database system is shut down"*) ;; *) die "PostgreSQL did not log a clean shutdown" ;; esac
ok "docker stop: clean shutdown, exit 0, $took s"
docker rm "$B" >/dev/null
# The second start is given NO password: what it has must come from the volume.
run_container "$B" -v "$VOL:/var/lib/postgresql/data"
wait_ready "$B" || die "the second start on the same volume did not come up"
got="$(psql_in "$B" -c "SELECT count(*) FROM pgrdf.sparql('SELECT ?s ?p ?o WHERE { GRAPH <$GRAPH> { ?s ?p ?o } }')")"
[ "$got" = "5" ] || die "after the restart the graph holds '$got' triples, expected 5"
ok "the graph and its 5 triples are there after the restart"
got="$(psql_remote "$B" "$PASSWORD" -U postgres -c 'SELECT current_user')" || die "after the restart the password no longer works"
[ "$got" = "postgres" ] || die "unexpected answer over the network after the restart: $got"
log="$(docker logs "$B" 2>&1)"
case "$log" in *"network access:"*|*"The database cluster will be initialized"*) die "the second start initialised the data directory again" ;; esac
ok "the password set at first start still works; nothing was initialised again"

# ─────────────────────────────────────────────────────────────────────────────
step "⑨ POSTGRES_HOST_AUTH_METHOD=reject: inside the container only"
run_container "$C" -e POSTGRES_HOST_AUTH_METHOD=reject -e POSTGRES_PASSWORD="$PASSWORD"
wait_ready "$C" || die "the container with reject did not come up"
if out="$(psql_remote "$C" "$PASSWORD" -U postgres -c 'SELECT 1' 2>&1)"; then die "with reject, postgres logged in over the network: $out"; fi
case "$out" in *"pg_hba.conf rejects connection"*) ok "over the network: rejected, even with the right password" ;; *) die "the network login failed for another reason than the reject rule: $out" ;; esac
[ "$(psql_in "$C" -c 'SELECT current_user')" = "postgres" ] || die "with reject, psql inside the container stopped working"
ok "inside the container psql still works"

# ─────────────────────────────────────────────────────────────────────────────
step "⑩ POSTGRES_HOST_AUTH_METHOD=trust: open, and the log says so"
run_container "$D" -e POSTGRES_HOST_AUTH_METHOD=trust
wait_ready "$D" || die "the container with trust did not come up"
got="$(psql_remote "$D" "" -U postgres -c 'SELECT current_user')" || die "with trust, postgres could not log in over the network without a password"
[ "$got" = "postgres" ] || die "unexpected answer over the network: $got"
case "$(docker logs "$D" 2>&1)" in *"OPEN WITHOUT A PASSWORD"*) ;; *) die "the log does not warn that the database is open without a password" ;; esac
ok "over the network without a password: allowed, and the log warns in capitals"

# ─────────────────────────────────────────────────────────────────────────────
step "⑪ a mistyped access setting stops the first start before a database exists"
docker run -d --name "$E" --label "$SMOKE_LABEL=$OWN" -e POSTGRES_HOST_AUTH_METHOD=scram "$IMAGE" >/dev/null
state="$(wait_exited "$E")"
[ "$state" = "exited" ] || die "a container started with POSTGRES_HOST_AUTH_METHOD=scram is still $state; it must refuse to start"
[ "$(docker inspect -f '{{.State.ExitCode}}' "$E")" != "0" ] || die "the refused start exited 0"
# Read the log once into a variable: `docker logs | grep -q` under pipefail can
# fail when grep stops reading early, which would report a refusal that worked
# as one that did not.
refusal="$(docker logs "$E" 2>&1)"
case "$refusal" in *POSTGRES_HOST_AUTH_METHOD*) ;; *) die "the refusal does not name POSTGRES_HOST_AUTH_METHOD" ;; esac
case "$refusal" in *'database system is ready to accept connections'*) die "PostgreSQL started despite the bad setting" ;; esac
case "$refusal" in *'The database cluster will be initialized'*) die "initdb ran before the bad setting was refused" ;; esac
ok "POSTGRES_HOST_AUTH_METHOD=scram: refused by name, before initdb, non-zero exit"

# ─────────────────────────────────────────────────────────────────────────────
step "⑫ docker's own health verdict"
h="$(wait_healthy "$A")"
[ "$h" = "healthy" ] || die "docker reports the container '$h', expected healthy"
ok "docker reports the container healthy"

printf '\nsmoke-core: PASS (%d checks) — %s\n' "$n" "$IMAGE"
