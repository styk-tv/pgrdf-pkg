#!/usr/bin/env bash
# smoke.sh — what the two smoke scripts share. Sourced, not run.
#
# The caller sets, before sourcing:
#   IMAGE       the image under test
#   OWN         the value of this run's label (so cleanup touches nothing else)
#   NET         the docker network it creates
#   CONTAINERS  the container names it may create, space separated
#   VOLUMES     the volume names it may create, space separated (may be empty)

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

# run_container <name> [docker run options...]  — detached, labelled, on NET,
# and with an anonymous data volume that goes away with the container.
run_container() {
  local name="$1"; shift
  docker run -d --name "$name" --label "$SMOKE_LABEL=$OWN" --network "$NET" "$@" "$IMAGE" >/dev/null
}

# json <python expression over d>   — reads one JSON document on stdin.
json() { python3 -c 'import sys, json
d = json.load(sys.stdin)
v = eval(sys.argv[1])
print(json.dumps(v) if isinstance(v, (dict, list)) else ("" if v is None else str(v).lower() if isinstance(v, bool) else v))' "$1"; }

psql_in() { local c="$1"; shift; docker exec "$c" psql -v ON_ERROR_STOP=1 -tA "$@"; }

# A PostgreSQL client that is NOT inside the server's container: the image's
# own psql, started on the same docker network. It reaches the server the way
# anything outside the container does, through the network.
psql_remote() { local host="$1" pw="$2"; shift 2; docker run --rm --network "$NET" -e PGPASSWORD="$pw" --entrypoint /usr/lib/postgresql/18/bin/psql "$IMAGE" -h "$host" -d postgres -w -v ON_ERROR_STOP=1 -tA "$@"; }

# wait_ready <container>  — PostgreSQL accepts connections (60 s at most).
wait_ready() {
  local c="$1"
  for _ in $(seq 1 60); do
    if docker exec "$c" pg_isready -q -h /var/run/postgresql >/dev/null 2>&1; then return 0; fi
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
# listens on, sorted, space separated. Read from /proc with the shell alone:
# the images carry no netstat or ss. One listener is docker's, not the
# image's, and is left out by its address: the resolver docker puts at
# 127.0.0.11 (on a port it picks) in every container on a user-defined network.
listening_ports() {
  docker exec "$1" /bin/sh -c 'for f in /proc/net/tcp /proc/net/tcp6; do while read -r l; do echo "$l"; done < "$f"; done' \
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

# assert_versions <container>  — PostgreSQL and pgRDF at the pinned versions,
# pgRDF preloaded. Uses PIN_* from lib/pins.sh.
assert_versions() {
  local c="$1" got
  got="$(psql_in "$c" -c 'SHOW server_version' | head -1)"
  case "$got" in "$PIN_POSTGRES_SERVER_VERSION"|"$PIN_POSTGRES_SERVER_VERSION "*) ok "server_version $got" ;; *) die "server_version is '$got', the Dockerfile pins $PIN_POSTGRES_SERVER_VERSION" ;; esac
  got="$(psql_in "$c" -c "SELECT extversion FROM pg_extension WHERE extname='pgrdf'")"
  [ "$got" = "$PIN_PGRDF_VERSION" ] || die "pgrdf extversion is '$got', the Dockerfile pins $PIN_PGRDF_VERSION"
  got="$(psql_in "$c" -c 'SELECT pgrdf.version()')"
  [ "$got" = "$PIN_PGRDF_VERSION" ] || die "pgrdf.version() is '$got', the Dockerfile pins $PIN_PGRDF_VERSION"
  got="$(psql_in "$c" -c 'SELECT pgrdf.build_id()')"
  [ "$got" = "v$PIN_PGRDF_VERSION" ] || die "pgrdf.build_id() is '$got', expected v$PIN_PGRDF_VERSION"
  ok "pgRDF $PIN_PGRDF_VERSION: extension, library and build id agree"
  got="$(psql_in "$c" -c "SELECT pgrdf.stats()->>'shmem_ready'")"
  [ "$got" = "true" ] || die "pgRDF is installed but not preloaded (shmem_ready=$got)"
  ok "pgRDF is preloaded (shmem_ready)"
  got="$(docker image inspect "$IMAGE" --format '{{ index .Config.Labels "tv.styk.pgrdf.version" }}')"
  [ "$got" = "$PIN_PGRDF_VERSION" ] || die "the image's tv.styk.pgrdf.version label is '$got', the running pgRDF is $PIN_PGRDF_VERSION"
  ok "the image's label names the pgRDF it runs ($got)"
}

# load_sample <container> <graph iri>  — five triples, through the image's psql.
load_sample() {
  local c="$1" graph="$2" got
  psql_in "$c" -c "SELECT pgrdf.add_graph('$graph')" >/dev/null
  got="$(docker exec -i "$c" psql -v ON_ERROR_STOP=1 -tA <<SQL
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
