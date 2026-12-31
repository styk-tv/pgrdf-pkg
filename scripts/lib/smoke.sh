#!/usr/bin/env bash
# smoke.sh — what the two smoke scripts share. Sourced, not run.
#
# The caller sets, before sourcing:
#   IMAGE       the image under test
#   OWN         the value of this run's label (so cleanup touches nothing else)
#   NET         the docker network it creates
#   CONTAINERS  the container names it may create, space separated
#   VOLUMES     the volume names it may create, space separated (may be empty)
# and has sourced lib/pins.sh (the client image below is the pinned PostgreSQL).
#
# THE IMAGES UNDER TEST CARRY NO CLIENT AND NO SHELL, so nothing here uses
# `docker exec`. SQL goes in the way it does for anyone: from a PostgreSQL
# client outside the container, over the network, with a password. Facts about
# the inside of a container (what listens, what runs) are read from beside it,
# by a second container that shares its network or process namespace.

SMOKE_LABEL="tv.styk.pgrdf-pkg.smoke"

n=0
ok()   { n=$((n + 1)); printf '  ✓ %s\n' "$1"; }
step() { printf '\n── %s\n' "$1"; }
die() {
  printf '\n  ✗ %s\n' "$1" >&2
  local c
  for c in $CONTAINERS; do
    if docker inspect "$c" >/dev/null 2>&1; then
      printf '\n  ── last log lines of %s\n' "$c" >&2
      docker logs "$c" 2>&1 | tail -25 | sed 's/^/    /' >&2
    fi
  done
  exit 1
}

# Only what a smoke created is ever removed: everything it creates carries its
# label, and anything of that name without the label stops the run instead.
remove_owned() {
  local c v l
  for c in $CONTAINERS; do
    if docker inspect "$c" >/dev/null 2>&1; then
      l="$(docker inspect -f "{{ index .Config.Labels \"$SMOKE_LABEL\" }}" "$c" 2>/dev/null || true)"
      [ "$l" = "$OWN" ] || { echo "refusing to remove container '$c': not created by this smoke" >&2; exit 1; }
      docker rm -f "$c" >/dev/null
    fi
  done
  for v in $VOLUMES; do
    if docker volume inspect "$v" >/dev/null 2>&1; then
      l="$(docker volume inspect -f "{{ index .Labels \"$SMOKE_LABEL\" }}" "$v" 2>/dev/null || true)"
      [ "$l" = "$OWN" ] || { echo "refusing to remove volume '$v': not created by this smoke" >&2; exit 1; }
      docker volume rm "$v" >/dev/null
    fi
  done
  if docker network inspect "$NET" >/dev/null 2>&1; then
    l="$(docker network inspect -f "{{ index .Labels \"$SMOKE_LABEL\" }}" "$NET" 2>/dev/null || true)"
    [ "$l" = "$OWN" ] || { echo "refusing to remove network '$NET': not created by this smoke" >&2; exit 1; }
    docker network rm "$NET" >/dev/null
  fi
}

# run_container <name> [docker run options...] [-- postgres options...]
# Detached, labelled, on NET. What follows `--` goes after the image name: the
# image's entry point is postgres, so those are PostgreSQL's own options.
run_container() {
  local name="$1"; shift
  local opts=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do opts+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  docker run -d --name "$name" --label "$SMOKE_LABEL=$OWN" --network "$NET" ${opts[@]+"${opts[@]}"} "$IMAGE" "$@" >/dev/null
}

# json <python expression over d>   — reads one JSON document on stdin.
json() { python3 -c 'import sys, json
d = json.load(sys.stdin)
v = eval(sys.argv[1])
print(json.dumps(v) if isinstance(v, (dict, list)) else ("" if v is None else str(v).lower() if isinstance(v, bool) else v))' "$1"; }

# The client: psql from the official PostgreSQL image the Dockerfile pins.
CLIENT_IMAGE="${SMOKE_CLIENT_IMAGE:-$PIN_POSTGRES_IMAGE}"

# The server program inside the images under test. Named outright where a
# check runs postgres by itself (single-user mode, `postgres -C`): pgrdf-core's
# entry point is this program, pgrdf's is the supervisor.
POSTGRES=/usr/lib/postgresql/18/bin/postgres

# psql_remote <host> <password> [psql options...]  — one psql, outside the
# server's container, on the smoke's network. Never prompts (-w).
psql_remote() {
  local host="$1" pw="$2"; shift 2
  docker run --rm --network "$NET" -e PGPASSWORD="$pw" --entrypoint psql "$CLIENT_IMAGE" \
    -h "$host" -d postgres -w -v ON_ERROR_STOP=1 -tA "$@" </dev/null
}

# sql <container> <password> [psql options...]  — as the postgres superuser.
sql() { local c="$1" pw="$2"; shift 2; psql_remote "$c" "$pw" -U postgres "$@"; }

# set_password <volume> <password>  — THE DOCUMENTED WAY (README, "A
# password"): PostgreSQL's single-user mode on the volume, before the server
# is started on it. Single-user mode exits 0 whatever the statement did, so
# the caller proves the result by logging in.
set_password() {
  printf "ALTER ROLE postgres PASSWORD '%s';\n" "$2" \
    | docker run --rm -i --label "$SMOKE_LABEL=$OWN" -v "$1:/var/lib/postgresql/data" --entrypoint "$POSTGRES" "$IMAGE" --single postgres >/dev/null 2>&1
}

# wait_ready <container>  — PostgreSQL says it accepts connections (60 s at most).
wait_ready() {
  local c="$1"
  for _ in $(seq 1 60); do
    case "$(docker logs "$c" 2>&1)" in *"database system is ready to accept connections"*) return 0 ;; esac
    [ "$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null)" = "running" ] || return 1
    sleep 1
  done
  return 1
}

# wait_exited <container>  — prints the final state; 40 s at most.
wait_exited() {
  local c="$1" state=""
  for _ in $(seq 1 40); do
    state="$(docker inspect -f '{{.State.Status}}' "$c")"
    [ "$state" = "exited" ] && break
    sleep 1
  done
  printf '%s' "$state"
}

# wait_healthy <container>  — docker's own verdict from the image's HEALTHCHECK.
wait_healthy() {
  local c="$1" h=""
  for _ in $(seq 1 90); do
    h="$(docker inspect -f '{{.State.Health.Status}}' "$c")"
    [ "$h" = "healthy" ] && break
    [ "$h" = "unhealthy" ] && break
    sleep 1
  done
  printf '%s' "$h"
}

# listening_ports <container>  — the TCP ports something in the container
# listens on, sorted, space separated. Read from /proc/net by a second
# container in the same network namespace. One listener is docker's, not the
# image's, and is left out by its address: the resolver docker puts at
# 127.0.0.11 (on a port it picks) in every container on a user-defined network.
listening_ports() {
  docker run --rm --network "container:$1" --entrypoint cat "$CLIENT_IMAGE" /proc/net/tcp /proc/net/tcp6 \
    | python3 -c '
import sys
ports = set()
for line in sys.stdin:
    f = line.split()
    if len(f) > 3 and f[3] == "0A":          # TCP_LISTEN
        addr, port = f[1].rsplit(":", 1)
        if addr == "0B00007F":               # 127.0.0.11: the resolver docker adds
            continue
        ports.add(int(port, 16))
print(" ".join(str(p) for p in sorted(ports)))'
}

# image_files <image>  — every path in the image's file system, one per line.
# The image is not started.
image_files() {
  local cid
  cid="$(docker create --label "$SMOKE_LABEL=$OWN" "$1")"
  docker export "$cid" | tar -tf -
  docker rm "$cid" >/dev/null
}

# image_setting <name>  — a PostgreSQL setting as the image's own server reads
# it from its configuration (`postgres -C`), without starting the server.
image_setting() { docker run --rm --label "$SMOKE_LABEL=$OWN" --entrypoint "$POSTGRES" "$IMAGE" -C "$1"; }

# kill_in <container> <start of a command line>  — SIGKILL every process in
# the container whose command line starts that way. Sent from beside the
# container (same process namespace): the images carry no kill. Fails when
# nothing matched.
kill_in() {
  docker run --rm --pid "container:$1" --entrypoint bash "$CLIENT_IMAGE" -c '
    n=0
    for p in /proc/[0-9]*; do
      c="$({ tr "\0" " " < "$p/cmdline"; } 2>/dev/null)" || continue
      case "$c" in "$1"*) kill -9 "${p#/proc/}" && n=$((n + 1)) ;; esac
    done
    [ "$n" -ge 1 ]' _ "$2"
}

# assert_versions <container> <password>  — PostgreSQL and pgRDF at the pinned
# versions, pgRDF preloaded. Uses PIN_* from lib/pins.sh.
assert_versions() {
  local c="$1" pw="$2" got
  got="$(sql "$c" "$pw" -c 'SHOW server_version' | head -1)"
  case "$got" in "$PIN_POSTGRES_SERVER_VERSION"|"$PIN_POSTGRES_SERVER_VERSION "*) ok "server_version $got" ;; *) die "server_version is '$got', the Dockerfile pins $PIN_POSTGRES_SERVER_VERSION" ;; esac
  got="$(sql "$c" "$pw" -c "SELECT extversion FROM pg_extension WHERE extname='pgrdf'")"
  [ "$got" = "$PIN_PGRDF_VERSION" ] || die "pgrdf extversion is '$got', the Dockerfile pins $PIN_PGRDF_VERSION"
  got="$(sql "$c" "$pw" -c 'SELECT pgrdf.version()')"
  [ "$got" = "$PIN_PGRDF_VERSION" ] || die "pgrdf.version() is '$got', the Dockerfile pins $PIN_PGRDF_VERSION"
  got="$(sql "$c" "$pw" -c 'SELECT pgrdf.build_id()')"
  [ "$got" = "v$PIN_PGRDF_VERSION" ] || die "pgrdf.build_id() is '$got', expected v$PIN_PGRDF_VERSION"
  ok "pgRDF $PIN_PGRDF_VERSION: extension, library and build id agree"
  got="$(sql "$c" "$pw" -c "SELECT pgrdf.stats()->>'shmem_ready'")"
  [ "$got" = "true" ] || die "pgRDF is installed but not preloaded (shmem_ready=$got)"
  ok "pgRDF is preloaded (shmem_ready)"
  got="$(docker image inspect "$IMAGE" --format '{{ index .Config.Labels "tv.styk.pgrdf.version" }}')"
  [ "$got" = "$PIN_PGRDF_VERSION" ] || die "the image's tv.styk.pgrdf.version label is '$got', the running pgRDF is $PIN_PGRDF_VERSION"
  ok "the image's label names the pgRDF it runs ($got)"
}

# load_sample <container> <password> <graph iri>  — five triples, from outside.
load_sample() {
  local c="$1" pw="$2" graph="$3" got
  sql "$c" "$pw" -c "SELECT pgrdf.add_graph('$graph')" >/dev/null
  got="$(docker run --rm -i --network "$NET" -e PGPASSWORD="$pw" --entrypoint psql "$CLIENT_IMAGE" \
    -h "$c" -U postgres -d postgres -w -v ON_ERROR_STOP=1 -tA <<SQL
SELECT pgrdf.parse_turtle(\$\$
@prefix ex:   <http://example.org/> .
@prefix foaf: <http://xmlns.com/foaf/0.1/> .
ex:alice a ex:Engineer ; foaf:name "Alice" ; foaf:knows ex:bob .
ex:bob   a ex:Manager  ; foaf:name "Bob" .
\$\$, pgrdf.graph_id('$graph'));
SQL
)"
  [ "$got" = "5" ] || die "loading the sample graph read '$got' triples, expected 5"
}

# assert_unicode <container> <password> <graph iri>  — SPARQL's case functions
# know letters beyond ASCII. They follow the database's locale, which is fixed
# when the database is created. Needs load_sample's graph (one ex:Manager).
assert_unicode() {
  local c="$1" pw="$2" graph="$3" got
  got="$(sql "$c" "$pw" -c "SELECT * FROM pgrdf.sparql('SELECT (UCASE(\"élan\") AS ?u) (LCASE(\"ÉLAN\") AS ?l) WHERE { GRAPH <$graph> { ?s a <http://example.org/Manager> } }')" | json 'd["u"] + " " + d["l"]')"
  [ "$got" = "ÉLAN élan" ] || die "UCASE(\"élan\") and LCASE(\"ÉLAN\") give '$got', expected 'ÉLAN élan'"
  got="$(sql "$c" "$pw" -c "SELECT count(*) FROM pgrdf.sparql('SELECT ?s WHERE { GRAPH <$graph> { ?s a <http://example.org/Manager> FILTER(REGEX(\"élan\", \"^ÉLAN\", \"i\")) } }')")"
  [ "$got" = "1" ] || die "REGEX(\"élan\", \"^ÉLAN\", \"i\") did not match"
  ok "UCASE, LCASE and REGEX(…, \"i\") handle letters beyond ASCII (é, É)"
}
