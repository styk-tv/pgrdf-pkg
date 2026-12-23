#!/usr/bin/env bash
# smoke-pgrdf.sh — the gate for the pgrdf image (pgrdf-core plus the console).
#
#   bash scripts/smoke-pgrdf.sh [image]        default: pgrdf:local
#
# What it proves, in the order a person meets it:
#   a plain `docker run` comes up with the console connected to the database as
#   its own read-only role; data loaded through psql shows in the console and
#   answers over /mcp; nothing the console can reach is able to write; and the
#   database is closed to the network until a password is supplied.
#
# Every check reads a RUNNING container. Versions come from the Dockerfile's
# pins (lib/pins.sh), never from a literal kept here.
#
# Optional: CONSOLE_REF=<image ref> — the console image this one was built
# from, for this host's architecture. When set, the console binary inside the
# image is compared byte for byte with the one in that image.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/pins.sh
source "$ROOT/scripts/lib/pins.sh"

IMAGE="${1:-pgrdf:local}"
PREFIX="${SMOKE_PREFIX:-pgrdf-pkg-smoke}"
OWN="pgrdf"
NET="$PREFIX-pgrdf-net"
C1="$PREFIX-pgrdf-a"      # no settings at all
C2="$PREFIX-pgrdf-b"      # a password supplied, /mcp started off
C3="$PREFIX-pgrdf-c"      # a mistyped setting, which must stop the first start
CONTAINERS="$C1 $C2 $C3"
VOLUMES=""
P1="${SMOKE_CONSOLE_PORT:-53313}"
P2="${SMOKE_CONSOLE_PORT_B:-53314}"
ROLE="pgrdf_mcp__pgrdf"
GRAPH="http://example.org/smoke/people"
PASSWORD="smoke-$(date +%s)-pw"

# shellcheck source=lib/smoke.sh
source "$ROOT/scripts/lib/smoke.sh"
trap 'remove_owned' EXIT

api()  { curl -sS -m 10 "http://localhost:$1$2"; }
mcp()  { curl -sS -m 20 -X POST "http://localhost:$1/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d "$2"; }
http() { curl -sS -m 10 -o /dev/null -w '%{http_code}' "$@"; }

wait_for_door() {
  local port="$1" out
  for _ in $(seq 1 90); do
    out="$(curl -s -m 3 "http://localhost:$port/api/door" || true)"
    case "$out" in *'"outcome":"result"'*) return 0 ;; esac
    sleep 1
  done
  return 1
}

echo "smoke: $IMAGE"
echo "expecting: PostgreSQL $PIN_POSTGRES_SERVER_VERSION · pgRDF $PIN_PGRDF_VERSION · console $PIN_CONSOLE_VERSION"

remove_owned
docker network create --label "$SMOKE_LABEL=$OWN" "$NET" >/dev/null

# ─────────────────────────────────────────────────────────────────────────────
step "① a plain docker run: no settings, no volume, one published port"
run_container "$C1" -p "127.0.0.1:$P1:3303"
wait_for_door "$P1" || die "the console did not report a connected database within 90 s (GET /api/door never said outcome result)"
ok "console answers and its door reports a result"

# ─────────────────────────────────────────────────────────────────────────────
step "② the database: PostgreSQL and pgRDF at the pinned versions, pgRDF preloaded"
assert_versions "$C1"

# ─────────────────────────────────────────────────────────────────────────────
step "③ the console: its version, the role it holds, the floor it needs"
door="$(api "$P1" /api/door)"
got="$(printf '%s' "$door" | json "d['data']['core']['version']")"
[ "$got" = "$PIN_CONSOLE_VERSION" ] || die "the running console reports version '$got', the Dockerfile pins $PIN_CONSOLE_VERSION"
got="$(docker run --rm --entrypoint /usr/local/bin/pgrdf-console "$IMAGE" --version)"
[ "$got" = "pgrdf-web-console $PIN_CONSOLE_VERSION" ] || die "--version prints '$got', expected 'pgrdf-web-console $PIN_CONSOLE_VERSION'"
got="$(docker image inspect "$IMAGE" --format '{{ index .Config.Labels "tv.styk.pgrdf.console.version" }}')"
[ "$got" = "$PIN_CONSOLE_VERSION" ] || die "the image's tv.styk.pgrdf.console.version label is '$got', the running console is $PIN_CONSOLE_VERSION"
ok "console $PIN_CONSOLE_VERSION (the running server, --version and the image's label agree with the pin)"
[ "$(printf '%s' "$door" | json "d['data']['role']['connected_as']")" = "$ROLE" ] || die "the console is not connected as $ROLE: $door"
[ "$(printf '%s' "$door" | json "d['data']['role']['verdict']")" = "confirmed" ] || die "the console did not confirm its role: $door"
ok "connected as $ROLE, confirmed"
[ "$(printf '%s' "$door" | json "d['data']['engine']['version']")" = "$PIN_PGRDF_VERSION" ] || die "the console sees another pgRDF than the pin: $door"
[ "$(printf '%s' "$door" | json "d['data']['engine']['citable']")" = "true" ] || die "the console reports the engine's three version planes disagree: $door"
[ "$(printf '%s' "$door" | json "d['data']['floor']['met']")" = "true" ] || die "the console's pgRDF floor is not met: $door"
ok "the console's pgRDF floor ($(printf '%s' "$door" | json "d['data']['floor']['required']")) is met by $PIN_PGRDF_VERSION"
[ "$(printf '%s' "$door" | json "d['data']['posture']")" = "read-only" ] || die "the default posture is not read-only: $door"
ok "posture read-only"
if [ -n "${CONSOLE_REF:-}" ]; then
  tmp="$(mktemp -d)"
  cid="$(docker create "$CONSOLE_REF")"; docker cp "$cid:/pgrdf-console" "$tmp/upstream" >/dev/null; docker rm "$cid" >/dev/null
  docker cp "$C1:/usr/local/bin/pgrdf-console" "$tmp/packaged" >/dev/null
  a="$(shasum -a 256 "$tmp/upstream" | awk '{print $1}')"; b="$(shasum -a 256 "$tmp/packaged" | awk '{print $1}')"
  rm -rf "$tmp"
  [ "$a" = "$b" ] || die "the console binary in the image ($b) is not the one in $CONSOLE_REF ($a)"
  ok "console binary is byte for byte the one in $CONSOLE_REF"
fi

# ─────────────────────────────────────────────────────────────────────────────
step "④ data loaded through psql is what the console and /mcp read"
load_sample "$C1" "$GRAPH"
ok "5 triples loaded as the superuser, through the image's own psql"
graphs="$(api "$P1" /api/graphs)"
[ "$(printf '%s' "$graphs" | json "d['outcome']")" = "result" ] || die "GET /api/graphs: $graphs"
[ "$(printf '%s' "$graphs" | json "d['data']['totals']['scope']")" = "all" ] || die "the console lists only its own graphs, not every graph: $graphs"
got="$(printf '%s' "$graphs" | json "[g['asserted'] for g in d['data']['graphs'] if g['iri'] == '$GRAPH']")"
[ "$got" = "[5]" ] || die "the console does not list <$GRAPH> with 5 triples (got $got)"
ok "the console lists a graph another role loaded, with its 5 triples"
status="$(mcp "$P1" '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pgrdf_status","arguments":{}}}')"
[ "$(printf '%s' "$status" | json "d['result'].get('isError', False)")" = "false" ] || die "/mcp pgrdf_status: $status"
text="$(printf '%s' "$status" | json "d['result']['content'][0]['text']")"
case "$text" in *"pgRDF $PIN_PGRDF_VERSION"*"server $PIN_CONSOLE_VERSION"*) ;; *) die "/mcp pgrdf_status does not report pgRDF $PIN_PGRDF_VERSION and server $PIN_CONSOLE_VERSION: $text" ;; esac
case "$text" in *"$ROLE · confirmed · posture read-only"*) ;; *) die "/mcp pgrdf_status does not confirm the role and posture: $text" ;; esac
case "$text" in *"temp          guarded"*) ;; *) die "/mcp pgrdf_status reports the temp-file guard missing: $text" ;; esac
ok "/mcp answers from the database (status: role confirmed, read-only, temp guarded)"
q="$(mcp "$P1" "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"pgrdf_query\",\"arguments\":{\"query\":\"SELECT (COUNT(*) AS ?n) WHERE { GRAPH <$GRAPH> { ?s ?p ?o } }\"}}}")"
text="$(printf '%s' "$q" | json "d['result']['content'][0]['text']")"
case "$text" in *'{"n":"5"}'*) ok "/mcp pgrdf_query counts the 5 triples" ;; *) die "/mcp pgrdf_query did not count 5 triples: $text" ;; esac
got="$(mcp "$P1" '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' | json "len(d['result']['tools'])")"
[ "$got" -ge 1 ] || die "/mcp lists no tools"
ok "/mcp lists $got tools"

# ─────────────────────────────────────────────────────────────────────────────
step "⑤ nothing the console can reach is able to write"
# The controlled test: each of these would SUCCEED if the role had been granted
# more than it should. They must fail, and the graph must not exist afterwards.
w="$(mcp "$P1" '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pgrdf_graph_create","arguments":{"iri":"urn:smoke:must-not-exist"}}}')"
# Judged by the result's error flag and by what is in the database afterwards
# (below), never by the wording of the refusal, which is the console's to change.
[ "$(printf '%s' "$w" | json "d['result'].get('isError', False)")" = "true" ] || die "a write tool over /mcp was NOT refused: $w"
ok "a write tool over /mcp is refused (the result is an error)"
if out="$(psql_in "$C1" -U "$ROLE" -c "SELECT pgrdf.add_graph('urn:smoke:must-not-exist')" 2>&1)"; then die "the console's role created a graph in SQL: $out"; fi
ok "PostgreSQL refuses pgrdf.add_graph() to $ROLE"
if out="$(psql_in "$C1" -U "$ROLE" -c "INSERT INTO pgrdf._pgrdf_graphs DEFAULT VALUES" 2>&1)"; then die "the console's role inserted into a pgRDF table: $out"; fi
case "$out" in *"permission denied"*) ok "PostgreSQL refuses a direct INSERT into a pgRDF table to $ROLE" ;; *) die "the direct INSERT failed for another reason than permission: $out" ;; esac
got="$(psql_in "$C1" -c "SELECT count(*) FROM pgrdf.graph_inventory() WHERE iri = 'urn:smoke:must-not-exist'")"
[ "$got" = "0" ] || die "a refused write left a graph behind"
got="$(psql_in "$C1" -c "SELECT rolsuper::int + rolcreatedb::int + rolcreaterole::int + rolreplication::int + rolbypassrls::int FROM pg_roles WHERE rolname = '$ROLE'")"
[ "$got" = "0" ] || die "$ROLE holds a role attribute it must not (super/createdb/createrole/replication/bypassrls)"
got="$(psql_in "$C1" -c "SELECT (rolpassword IS NULL)::int FROM pg_authid WHERE rolname = '$ROLE'")"
[ "$got" = "1" ] || die "$ROLE has a password; none may be set by the image"
ok "$ROLE: no superuser, createdb, createrole, replication or bypassrls; no password"

# ─────────────────────────────────────────────────────────────────────────────
step "⑥ who runs what, and what listens"
# `docker top` needs the pid column in what it asks ps for.
top="$(docker top "$C1" -eo pid,uid,args)" || die "docker top failed"
printf '%s\n' "$top" | awk '$3 ~ /pgrdf-console$/ { found = 1; if ($2 != 65532) bad = 1 } END { exit (found && !bad) ? 0 : 1 }' || die "the console does not run as uid 65532: $top"
printf '%s\n' "$top" | awk '$3 ~ /bin\/postgres$/ { found = 1; if ($2 != 999) bad = 1 } END { exit (found && !bad) ? 0 : 1 }' || die "PostgreSQL does not run as uid 999: $top"
printf '%s\n' "$top" | awk 'NR > 1 && $2 == 0 && $3 !~ /pgrdf-supervisor$/ { bad = 1 } END { exit bad ? 1 : 0 }' || die "a process other than the supervisor runs as root: $top"
ok "console runs as uid 65532, PostgreSQL as uid 999 (only the supervisor, which listens on nothing, is root)"
got="$(listening_ports "$C1")"
[ "$got" = "3303 5432" ] || die "the container listens on '$got', expected 3303 and 5432 only"
got="$(docker image inspect "$IMAGE" --format '{{json .Config.ExposedPorts}}')"
[ "$got" = '{"3303/tcp":{},"5432/tcp":{}}' ] || die "the image declares ports $got, expected 3303/tcp and 5432/tcp"
ok "listens on 3303 (console) and 5432 (PostgreSQL) and nothing else; the image declares the same two"
docker exec "$C1" /usr/local/bin/pgrdf-console --health || die "the image's own HEALTHCHECK command failed"
ok "the HEALTHCHECK command passes"
[ "$(http -H 'Host: not-this-machine.example' "http://localhost:$P1/api/door")" = "403" ] || die "the console answered a request for a host name it was not told about"
ok "a request naming another host is refused (403)"

# ─────────────────────────────────────────────────────────────────────────────
step "⑦ the database is closed to the network until a password is supplied"
if out="$(psql_remote "$C1" "" -U postgres -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with no password: $out"; fi
case "$out" in *"no password supplied"*|*"password authentication failed"*) ok "postgres over the network, no password: refused" ;; *) die "the network login failed for an unexpected reason: $out" ;; esac
if out="$(psql_remote "$C1" "anything" -U postgres -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with a guessed password: $out"; fi
ok "postgres over the network, a guessed password: refused (the role has none)"
if out="$(psql_remote "$C1" "" -U "$ROLE" -c 'SELECT 1' 2>&1)"; then die "$ROLE logged in over the network with no password: $out"; fi
ok "$ROLE over the network: refused"

run_container "$C2" -p "127.0.0.1:$P2:3303" -e POSTGRES_PASSWORD="$PASSWORD" -e CONSOLE_MCP=off
wait_for_door "$P2" || die "the second container (password supplied, /mcp off) did not come up"
got="$(psql_remote "$C2" "$PASSWORD" -U postgres -c 'SELECT current_user')" || die "postgres could not log in over the network with the supplied password"
[ "$got" = "postgres" ] || die "unexpected answer over the network: $got"
ok "with POSTGRES_PASSWORD set: postgres logs in over the network with it"
if out="$(psql_remote "$C2" "not-$PASSWORD" -U postgres -c 'SELECT 1' 2>&1)"; then die "postgres logged in with the WRONG password: $out"; fi
ok "and a wrong password is refused"
case "$(docker logs "$C2" 2>&1)" in *"$PASSWORD"*) die "the password appears in the container's log" ;; esac
ok "the password is not printed in the container's log"

# ─────────────────────────────────────────────────────────────────────────────
step "⑧ /mcp can be started off"
code="$(http -X POST "http://localhost:$P2/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')"
[ "$code" = "503" ] || die "with CONSOLE_MCP=off, POST /mcp answered $code, expected 503"
[ "$(api "$P2" /api/door | json "d['outcome']")" = "result" ] || die "with /mcp off the console's own door stopped answering"
ok "CONSOLE_MCP=off: /mcp answers 503 while the console itself keeps working"

# ─────────────────────────────────────────────────────────────────────────────
step "⑨ a mistyped access setting stops the first start before a database exists"
docker run -d --name "$C3" --label "$SMOKE_LABEL=$OWN" -e POSTGRES_HOST_AUTH_METHOD=scram "$IMAGE" >/dev/null
state="$(wait_exited "$C3")"
[ "$state" = "exited" ] || die "a container started with POSTGRES_HOST_AUTH_METHOD=scram is still $state; it must refuse to start"
[ "$(docker inspect -f '{{.State.ExitCode}}' "$C3")" != "0" ] || die "the refused start exited 0"
# Read the log once into a variable: `docker logs | grep -q` under pipefail can
# fail when grep stops reading early, which would report a refusal that worked
# as one that did not.
refusal="$(docker logs "$C3" 2>&1)"
case "$refusal" in *POSTGRES_HOST_AUTH_METHOD*) ;; *) die "the refusal does not name POSTGRES_HOST_AUTH_METHOD" ;; esac
case "$refusal" in *'database system is ready to accept connections'*) die "PostgreSQL started despite the bad setting" ;; esac
case "$refusal" in *'The database cluster will be initialized'*) die "initdb ran before the bad setting was refused" ;; esac
ok "POSTGRES_HOST_AUTH_METHOD=scram: refused by name, before initdb, non-zero exit"

# ─────────────────────────────────────────────────────────────────────────────
step "⑩ what is installed, and docker's own health verdict"
got="$(psql_in "$C1" -c "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension")"
[ "$got" = "pgrdf,plpgsql" ] || die "unexpected extensions installed: $got"
ok "extensions installed: $got"
h="$(wait_healthy "$C1")"
[ "$h" = "healthy" ] || die "docker reports the container '$h', expected healthy"
ok "docker reports the container healthy"

# ─────────────────────────────────────────────────────────────────────────────
step "⑪ a clean stop"
t0="$(date +%s)"
docker stop -t 30 "$C1" >/dev/null
took=$(( $(date +%s) - t0 ))
code="$(docker inspect -f '{{.State.ExitCode}}' "$C1")"
[ "$code" = "0" ] || die "docker stop: the container exited $code, expected 0"
[ "$took" -lt 20 ] || die "docker stop took $took s"
case "$(docker logs "$C1" 2>&1)" in *"database system is shut down"*) ;; *) die "PostgreSQL did not log a clean shutdown" ;; esac
ok "docker stop: both programs stopped, PostgreSQL shut down cleanly, exit 0, $took s"

printf '\nsmoke-pgrdf: PASS (%d checks) — %s\n' "$n" "$IMAGE"
