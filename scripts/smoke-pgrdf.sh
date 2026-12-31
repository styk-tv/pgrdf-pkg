#!/usr/bin/env bash
# smoke-pgrdf.sh — the gate for the pgrdf image (PostgreSQL, pgRDF, the console).
#
#   bash scripts/smoke-pgrdf.sh [image]        default: pgrdf:local
#
# What it proves, in the order a person meets it:
#   a plain `docker run` comes up with the console connected to the database as
#   its own read-only role; the supervisor that runs the two is not root, and
#   nothing else is; when PostgreSQL or the console ends by itself the
#   container stops (the default), or the one that ended is started again
#   (SUPERVISOR_ON_EXIT=restart); data loaded from outside shows in the console
#   and answers over /mcp; nothing the console can reach is able to write; and
#   the database is closed to the network until a password is set.
#
# The image has no client and no shell: SQL is sent from a PostgreSQL client
# outside the container (lib/smoke.sh). Versions come from the Dockerfile's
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
C1="$PREFIX-pgrdf-a"      # a plain docker run: no arguments, no named volume
C2="$PREFIX-pgrdf-b"      # a named volume with a password set on it
C3="$PREFIX-pgrdf-c"      # /mcp started off, SUPERVISOR_ON_EXIT=restart
C4="$PREFIX-pgrdf-d"      # the one whose PostgreSQL is killed
VOL="$PREFIX-pgrdf-data"
CONTAINERS="$C1 $C2 $C3 $C4"
VOLUMES="$VOL"
P1="${SMOKE_CONSOLE_PORT:-53313}"
P2="${SMOKE_CONSOLE_PORT_B:-53314}"
P3="${SMOKE_CONSOLE_PORT_C:-53315}"
ROLE="pgrdf_mcp__pgrdf"
GRAPH="http://example.org/smoke/people"
PASSWORD="smoke-$(date +%s)-pw"
DATA="/var/lib/postgresql/data"

# shellcheck source=lib/smoke.sh
source "$ROOT/scripts/lib/smoke.sh"
trap 'remove_owned' EXIT

api()  { curl -sS -m 10 "http://localhost:$1$2"; }
mcp()  { curl -sS -m 20 -X POST "http://localhost:$1/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d "$2"; }
http() { curl -sS -m 10 -o /dev/null -w '%{http_code}' "$@"; }
door_up() { case "$(curl -s -m 3 "http://localhost:$1/api/door" || true)" in *'"outcome":"result"'*) return 0 ;; esac; return 1; }
wait_for_door() { # <port> — the console reports a connected database (90 s at most)
  for _ in $(seq 1 90); do
    if door_up "$1"; then return 0; fi
    sleep 1
  done
  return 1
}

echo "smoke: $IMAGE"
echo "expecting: PostgreSQL $PIN_POSTGRES_SERVER_VERSION · pgRDF $PIN_PGRDF_VERSION · console $PIN_CONSOLE_VERSION · nothing as root"

remove_owned
docker network create --label "$SMOKE_LABEL=$OWN" "$NET" >/dev/null

# ─────────────────────────────────────────────────────────────────────────────
step "① a plain docker run: no arguments, no volume, one published port"
run_container "$C1" -p "127.0.0.1:$P1:3303"
wait_for_door "$P1" || die "the console did not report a connected database within 90 s (GET /api/door never said outcome result)"
ok "console answers and its door reports a result"

# ─────────────────────────────────────────────────────────────────────────────
step "② the image: a supervisor runs PostgreSQL and the console, and nothing is root"
cfg() { docker image inspect "$IMAGE" --format "$1"; }
got="$(cfg '{{json .Config.Entrypoint}} {{json .Config.Cmd}}')"
[ "$got" = '["/usr/local/bin/pgrdf-supervisor"] null' ] || die "entry point and command are $got, expected the supervisor and no command"
[ "$(cfg '{{.Config.User}}')" = "999:999" ] || die "the image's user is '$(cfg '{{.Config.User}}')', expected 999:999"
[ "$(cfg '{{.Config.StopSignal}}')" = "SIGTERM" ] || die "the stop signal is '$(cfg '{{.Config.StopSignal}}')', expected SIGTERM"
ok "the entry point is the supervisor, as uid 999, stopped with SIGTERM"
files="$(image_files "$IMAGE")"
got="$(printf '%s\n' "$files" | grep -E '(^|/)s?bin/[^/]+$' | sort | tr '\n' ' ')"
[ "$got" = "usr/lib/postgresql/18/bin/postgres usr/local/bin/pgrdf-console usr/local/bin/pgrdf-supervisor " ] || die "programs in the image: ${got}(expected postgres, pgrdf-console and pgrdf-supervisor only)"
ok "three programs in the image: postgres, pgrdf-console, pgrdf-supervisor (no shell, no launcher, no psql)"
got="$(printf '%s\n' "$files" | grep -E '^usr/lib/postgresql/18/lib/[^/]+$' | sed 's|.*/||' | sort | tr '\n' ' ')"
[ "$got" = "dict_snowball.so pgrdf.so plpgsql.so " ] || die "loadable modules in the image: $got"
ok "three loadable modules: pgRDF and the two PostgreSQL installs in every database"
[ "$(image_setting shared_preload_libraries)" = "pgrdf" ] || die "postgres -C shared_preload_libraries is not 'pgrdf'"
ok "pgRDF is preloaded by postgresql.conf, not by a command line"
got="$(cfg '{{range .Config.Env}}{{println .}}{{end}}' | grep '^SUPERVISOR_ON_EXIT=' || true)"
[ "$got" = "SUPERVISOR_ON_EXIT=stop" ] || die "the image's default is '$got', expected SUPERVISOR_ON_EXIT=stop"
ok "the default is SUPERVISOR_ON_EXIT=stop"
# `docker top` needs the pid column in what it asks ps for.
top="$(docker top "$C1" -eo pid,ppid,uid,args)" || die "docker top failed"
printf '%s\n' "$top" | awk 'NR > 1 { seen = 1; if ($3 != 999) bad = 1 } END { exit (seen && !bad) ? 0 : 1 }' || die "a process does not run as uid 999: $top"
ok "every process runs as uid 999, the supervisor included; nothing runs as root"
printf '%s\n' "$top" | awk '
  NR > 1 && $4 == "/usr/local/bin/pgrdf-supervisor" { sup = $1 }
  NR > 1 && $4 == "/usr/lib/postgresql/18/bin/postgres" { server_parent = $2 }
  NR > 1 && $4 == "/usr/local/bin/pgrdf-console" { console_parent = $2 }
  END { exit (sup != "" && server_parent == sup && console_parent == sup) ? 0 : 1 }' \
  || die "PostgreSQL and the console are not both started by the supervisor: $top"
ok "the supervisor is the parent of PostgreSQL and of the console"
if out="$(docker run --rm --label "$SMOKE_LABEL=$OWN" --user 0 "$IMAGE" 2>&1)"; then die "the image started as root: $out"; fi
case "$out" in *"refusing to run as root"*) ;; *) die "started with --user 0, the refusal does not say why: $out" ;; esac
case "$out" in *"database system is ready to accept connections"*) die "PostgreSQL started although the container was run as root" ;; esac
ok "started with --user 0 it refuses, by name, before starting anything"
if out="$(docker run --rm --label "$SMOKE_LABEL=$OWN" -e SUPERVISOR_ON_EXIT=sometimes "$IMAGE" 2>&1)"; then die "a mistyped SUPERVISOR_ON_EXIT was accepted: $out"; fi
case "$out" in *SUPERVISOR_ON_EXIT*) ;; *) die "the refusal does not name SUPERVISOR_ON_EXIT: $out" ;; esac
case "$out" in *"database system is ready to accept connections"*) die "PostgreSQL started despite the mistyped setting" ;; esac
ok "SUPERVISOR_ON_EXIT=sometimes: refused by name, before starting anything"

# ─────────────────────────────────────────────────────────────────────────────
step "③ the console: its version, the role it holds, the floor it needs"
door="$(api "$P1" /api/door)"
got="$(printf '%s' "$door" | json "d['data']['core']['version']")"
[ "$got" = "$PIN_CONSOLE_VERSION" ] || die "the running console reports version '$got', the Dockerfile pins $PIN_CONSOLE_VERSION"
got="$(docker run --rm --entrypoint /usr/local/bin/pgrdf-console "$IMAGE" --version)"
[ "$got" = "pgrdf-web-console $PIN_CONSOLE_VERSION" ] || die "--version prints '$got', expected 'pgrdf-web-console $PIN_CONSOLE_VERSION'"
got="$(cfg '{{ index .Config.Labels "tv.styk.pgrdf.console.version" }}')"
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
case "$(printf '%s' "$door" | json "d['data']['postgres']")" in "$PIN_POSTGRES_SERVER_VERSION"|"$PIN_POSTGRES_SERVER_VERSION "*) ok "the console reports PostgreSQL $PIN_POSTGRES_SERVER_VERSION" ;; *) die "the console reports another PostgreSQL than the pin: $door" ;; esac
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
step "④ what listens, and docker's own health verdict"
got="$(listening_ports "$C1")"
[ "$got" = "3303 5432" ] || die "the container listens on '$got', expected 3303 and 5432 only"
got="$(cfg '{{json .Config.ExposedPorts}}')"
[ "$got" = '{"3303/tcp":{},"5432/tcp":{}}' ] || die "the image declares ports $got, expected 3303/tcp and 5432/tcp"
ok "listens on 3303 (console) and 5432 (PostgreSQL) and nothing else; the image declares the same two"
[ "$(http -H 'Host: not-this-machine.example' "http://localhost:$P1/api/door")" = "403" ] || die "the console answered a request for a host name it was not told about"
ok "a request naming another host is refused (403)"
h="$(wait_healthy "$C1")"
[ "$h" = "healthy" ] || die "docker reports the container '$h', expected healthy"
ok "docker reports the container healthy (the console's own --health)"

# ─────────────────────────────────────────────────────────────────────────────
step "⑤ the database is closed to the network until a password is set"
if out="$(sql "$C1" "" -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with no password: $out"; fi
case "$out" in *"no password supplied"*|*"password authentication failed"*) ok "postgres over the network, no password: refused" ;; *) die "the network login failed for an unexpected reason: $out" ;; esac
if out="$(sql "$C1" "anything" -c 'SELECT 1' 2>&1)"; then die "postgres logged in over the network with a guessed password: $out"; fi
ok "postgres over the network, a guessed password: refused (the role has none)"
if out="$(psql_remote "$C1" "" -U "$ROLE" -c 'SELECT 1' 2>&1)"; then die "$ROLE logged in over the network with no password: $out"; fi
ok "$ROLE over the network: refused"

# ─────────────────────────────────────────────────────────────────────────────
step "⑥ the console dies: the container stops (the default)"
# The container ending takes the process that sent the kill with it (it shares
# the container's process namespace), so that command's own status says
# nothing here. What follows judges the result.
kill_in "$C1" /usr/local/bin/pgrdf-console >/dev/null 2>&1 || true
state="$(wait_exited "$C1")"
[ "$state" = "exited" ] || die "the console was killed and the container is still $state"
code="$(docker inspect -f '{{.State.ExitCode}}' "$C1")"
[ "$code" != "0" ] || die "the container ended with status 0 after the console was killed"
log="$(docker logs "$C1" 2>&1)"
case "$log" in *"console ended"*"Stopping the container"*) ;; *) die "the supervisor's log does not say the console ended and the container is stopped" ;; esac
case "$log" in *"database system is shut down"*) ;; *) die "PostgreSQL was not shut down cleanly when the container stopped" ;; esac
ok "the container stopped (exit $code), the log says why, and PostgreSQL shut down cleanly first"

# ─────────────────────────────────────────────────────────────────────────────
step "⑦ PostgreSQL dies: the container stops (the default)"
run_container "$C4"
wait_ready "$C4" || die "the fourth container did not come up"
kill_in "$C4" "$POSTGRES" >/dev/null 2>&1 || true
state="$(wait_exited "$C4")"
[ "$state" = "exited" ] || die "PostgreSQL was killed and the container is still $state"
code="$(docker inspect -f '{{.State.ExitCode}}' "$C4")"
[ "$code" != "0" ] || die "the container ended with status 0 after PostgreSQL was killed"
case "$(docker logs "$C4" 2>&1)" in *"postgres ended"*"Stopping the container"*) ;; *) die "the supervisor's log does not say PostgreSQL ended and the container is stopped" ;; esac
ok "the container stopped (exit $code) and the log says why"

# ─────────────────────────────────────────────────────────────────────────────
step "⑧ a password set with single-user mode; arguments go to PostgreSQL; data loaded from outside is what the console and /mcp read"
docker volume create --label "$SMOKE_LABEL=$OWN" "$VOL" >/dev/null
set_password "$VOL" "$PASSWORD" || die "postgres --single on the volume failed"
run_container "$C2" -p "127.0.0.1:$P2:3303" -v "$VOL:$DATA" -- -c max_connections=42
wait_for_door "$P2" || die "the container on the named volume did not come up"
got="$(sql "$C2" "$PASSWORD" -c 'SELECT current_user')" || die "postgres could not log in over the network with the password that was set"
[ "$got" = "postgres" ] || die "unexpected answer over the network: $got"
ok "postgres logs in over the network with the password that was set"
if out="$(sql "$C2" "not-$PASSWORD" -c 'SELECT 1' 2>&1)"; then die "postgres logged in with the WRONG password: $out"; fi
case "$(docker logs "$C2" 2>&1)" in *"$PASSWORD"*) die "the password appears in the container's log" ;; esac
ok "a wrong password is refused, and the password is not in the container's log"
got="$(sql "$C2" "$PASSWORD" -c 'SHOW max_connections')"
[ "$got" = "42" ] || die "max_connections is '$got' after -c max_connections=42"
ok "-c max_connections=42 after the image name reached PostgreSQL"
assert_versions "$C2" "$PASSWORD"
load_sample "$C2" "$PASSWORD" "$GRAPH"
assert_unicode "$C2" "$PASSWORD" "$GRAPH"
ok "5 triples loaded as the superuser, by a client outside the container"
graphs="$(api "$P2" /api/graphs)"
[ "$(printf '%s' "$graphs" | json "d['outcome']")" = "result" ] || die "GET /api/graphs: $graphs"
[ "$(printf '%s' "$graphs" | json "d['data']['totals']['scope']")" = "all" ] || die "the console lists only its own graphs, not every graph: $graphs"
got="$(printf '%s' "$graphs" | json "[g['asserted'] for g in d['data']['graphs'] if g['iri'] == '$GRAPH']")"
[ "$got" = "[5]" ] || die "the console does not list <$GRAPH> with 5 triples (got $got)"
ok "the console lists a graph another role loaded, with its 5 triples"
status="$(mcp "$P2" '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pgrdf_status","arguments":{}}}')"
[ "$(printf '%s' "$status" | json "d['result'].get('isError', False)")" = "false" ] || die "/mcp pgrdf_status: $status"
text="$(printf '%s' "$status" | json "d['result']['content'][0]['text']")"
case "$text" in *"pgRDF $PIN_PGRDF_VERSION"*"server $PIN_CONSOLE_VERSION"*) ;; *) die "/mcp pgrdf_status does not report pgRDF $PIN_PGRDF_VERSION and server $PIN_CONSOLE_VERSION: $text" ;; esac
case "$text" in *"$ROLE · confirmed · posture read-only"*) ;; *) die "/mcp pgrdf_status does not confirm the role and posture: $text" ;; esac
case "$text" in *"temp          guarded"*) ;; *) die "/mcp pgrdf_status reports the temp-file guard missing: $text" ;; esac
ok "/mcp answers from the database (status: role confirmed, read-only, temp guarded)"
q="$(mcp "$P2" "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"pgrdf_query\",\"arguments\":{\"query\":\"SELECT (COUNT(*) AS ?n) WHERE { GRAPH <$GRAPH> { ?s ?p ?o } }\"}}}")"
text="$(printf '%s' "$q" | json "d['result']['content'][0]['text']")"
case "$text" in *'{"n":"5"}'*) ok "/mcp pgrdf_query counts the 5 triples" ;; *) die "/mcp pgrdf_query did not count 5 triples: $text" ;; esac
got="$(mcp "$P2" '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' | json "len(d['result']['tools'])")"
[ "$got" -ge 1 ] || die "/mcp lists no tools"
ok "/mcp lists $got tools"

# ─────────────────────────────────────────────────────────────────────────────
step "⑨ nothing the console can reach is able to write"
# The controlled test: each of these would SUCCEED if the role had been granted
# more than it should. They must fail, and the graph must not exist afterwards.
w="$(mcp "$P2" '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pgrdf_graph_create","arguments":{"iri":"urn:smoke:must-not-exist"}}}')"
# Judged by the result's error flag and by what is in the database afterwards
# (below), never by the wording of the refusal, which is the console's to change.
[ "$(printf '%s' "$w" | json "d['result'].get('isError', False)")" = "true" ] || die "a write tool over /mcp was NOT refused: $w"
ok "a write tool over /mcp is refused (the result is an error)"
# As the role itself: the superuser takes the role's identity (SET ROLE), and
# PostgreSQL judges what follows by the role's own privileges.
if out="$(sql "$C2" "$PASSWORD" -c "SET ROLE $ROLE" -c "SELECT pgrdf.add_graph('urn:smoke:must-not-exist')" 2>&1)"; then die "the console's role created a graph in SQL: $out"; fi
ok "PostgreSQL refuses pgrdf.add_graph() to $ROLE"
if out="$(sql "$C2" "$PASSWORD" -c "SET ROLE $ROLE" -c "INSERT INTO pgrdf._pgrdf_graphs DEFAULT VALUES" 2>&1)"; then die "the console's role inserted into a pgRDF table: $out"; fi
case "$out" in *"permission denied"*) ok "PostgreSQL refuses a direct INSERT into a pgRDF table to $ROLE" ;; *) die "the direct INSERT failed for another reason than permission: $out" ;; esac
got="$(sql "$C2" "$PASSWORD" -c "SET ROLE $ROLE" -c "SELECT current_user" | tail -1)"
[ "$got" = "$ROLE" ] || die "the two refusals above were not judged as $ROLE (current_user was '$got')"
got="$(sql "$C2" "$PASSWORD" -c "SELECT count(*) FROM pgrdf.graph_inventory() WHERE iri = 'urn:smoke:must-not-exist'")"
[ "$got" = "0" ] || die "a refused write left a graph behind"
got="$(sql "$C2" "$PASSWORD" -c "SELECT rolsuper::int + rolcreatedb::int + rolcreaterole::int + rolreplication::int + rolbypassrls::int FROM pg_roles WHERE rolname = '$ROLE'")"
[ "$got" = "0" ] || die "$ROLE holds a role attribute it must not (super/createdb/createrole/replication/bypassrls)"
got="$(sql "$C2" "$PASSWORD" -c "SELECT (rolpassword IS NULL)::int FROM pg_authid WHERE rolname = '$ROLE'")"
[ "$got" = "1" ] || die "$ROLE has a password; none may be set by the image"
ok "$ROLE: no superuser, createdb, createrole, replication or bypassrls; no password"
got="$(sql "$C2" "$PASSWORD" -c "SELECT string_agg(extname, ',' ORDER BY extname) FROM pg_extension")"
[ "$got" = "pgrdf,plpgsql" ] || die "unexpected extensions installed: $got"
ok "extensions installed: $got"

# ─────────────────────────────────────────────────────────────────────────────
step "⑩ a clean stop"
t0="$(date +%s)"
docker stop -t 30 "$C2" >/dev/null
took=$(( $(date +%s) - t0 ))
code="$(docker inspect -f '{{.State.ExitCode}}' "$C2")"
[ "$code" = "0" ] || die "docker stop: the container exited $code, expected 0"
[ "$took" -lt 20 ] || die "docker stop took $took s"
case "$(docker logs "$C2" 2>&1)" in *"database system is shut down"*) ;; *) die "PostgreSQL did not log a clean shutdown" ;; esac
ok "docker stop: both programs stopped, PostgreSQL shut down cleanly, exit 0, $took s"

# ─────────────────────────────────────────────────────────────────────────────
step "⑪ the settings: /mcp started off, and SUPERVISOR_ON_EXIT=restart"
run_container "$C3" -p "127.0.0.1:$P3:3303" -e CONSOLE_MCP=off -e SUPERVISOR_ON_EXIT=restart
wait_for_door "$P3" || die "the container with /mcp off did not come up"
code="$(http -X POST "http://localhost:$P3/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')"
[ "$code" = "503" ] || die "with CONSOLE_MCP=off, POST /mcp answered $code, expected 503"
[ "$(api "$P3" /api/door | json "d['outcome']")" = "result" ] || die "with /mcp off the console's own door stopped answering"
ok "CONSOLE_MCP=off: /mcp answers 503 while the console itself keeps working"
kill_in "$C3" /usr/local/bin/pgrdf-console || die "could not kill the console"
if door_up "$P3"; then die "the console still answers right after it was killed"; fi
wait_for_door "$P3" || die "with SUPERVISOR_ON_EXIT=restart the console was not started again within 90 s"
[ "$(docker inspect -f '{{.State.Status}}' "$C3")" = "running" ] || die "with SUPERVISOR_ON_EXIT=restart the container stopped"
log="$(docker logs "$C3" 2>&1)"
case "$log" in *"console ended"*"starting it again"*) ;; *) die "the supervisor's log does not say the console was started again" ;; esac
got="$(printf '%s\n' "$log" | grep -c 'database system is ready to accept connections' || true)"
[ "$got" = "1" ] || die "PostgreSQL started $got times; the console's restart must not touch it"
ok "SUPERVISOR_ON_EXIT=restart: the console was killed and started again; the container and PostgreSQL never stopped"
kill_in "$C3" "$POSTGRES" || die "could not kill PostgreSQL"
started=""
for _ in $(seq 1 60); do
  started="$(docker logs "$C3" 2>&1 | grep -c 'database system is ready to accept connections' || true)"
  [ "$started" = "2" ] && break
  sleep 1
done
[ "$started" = "2" ] || die "with SUPERVISOR_ON_EXIT=restart PostgreSQL was not started again within 60 s (ready $started times)"
wait_for_door "$P3" || die "after PostgreSQL was started again the console did not reconnect within 90 s"
[ "$(docker inspect -f '{{.State.Status}}' "$C3")" = "running" ] || die "with SUPERVISOR_ON_EXIT=restart the container stopped"
ok "SUPERVISOR_ON_EXIT=restart: PostgreSQL was killed and started again, and the console reconnected"

printf '\nsmoke-pgrdf: PASS (%d checks) — %s\n' "$n" "$IMAGE"
