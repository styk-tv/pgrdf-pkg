# syntax=docker/dockerfile:1.7

# pgrdf-pkg — two images from one file.
#
#   pgrdf-core   PostgreSQL 18 with pgRDF. One port: 5432. No console, no MCP.
#   pgrdf        the same PostgreSQL and pgRDF, plus the pgRDF console: the UI,
#                /api and /mcp on port 3303, already connected to the database.
#
#   docker run -d --name pgrdf -p 127.0.0.1:3303:3303 ghcr.io/styk-tv/pgrdf
#   docker run -d --name pgrdf-core -p 127.0.0.1:5432:5432 -v pgrdf-data:/var/lib/postgresql/data ghcr.io/styk-tv/pgrdf-core
#
# POSTGRESQL IS CONFIGURED HERE, at build time, with PostgreSQL's own tools:
# `initdb` creates the database and writes its settings (--set), and
# `postgres --single` installs pgRDF. The finished database is a layer of the
# image; nothing prepares anything at start.
#
#   pgrdf-core   no helper program: the entry point is `postgres` itself.
#   pgrdf        two programs have to run, so its entry point is this repo's
#                supervisor: it starts `postgres` and the console and stops
#                the container when either ends. It never runs as root.
#
# In both, arguments to `docker run <image>` are PostgreSQL's own options (for
# example `-c max_connections=200`).
#
# Nothing upstream is compiled here. PostgreSQL comes from the official image,
# pgRDF from its attested bundle, the console from its own attested image. The
# only code built here is the supervisor, one small Go program.

# ── THE PINS ── every version and digest this repo consumes is written once,
# here. scripts/lib/pins.sh reads these lines; nothing else repeats them.
#
# Base images are pinned BY DIGEST, tag kept for the reader. A tag is not a
# pin: postgres:18.7-trixie is rebuilt in place when Debian updates a package
# (measured 2026-12-23: two pulls of that one tag differed in libc6, openssl
# and zstd).
ARG GOLANG_IMAGE=golang:1.24-trixie@sha256:5835f052b784aa39f2fe9070def3568605c8bc3fcd810f10402066348b61e716
ARG ORAS_IMAGE=ghcr.io/oras-project/oras:v1.2.2@sha256:cd549d80c4aa89638aea5964a3cd8193a6dd8abf939a43b5d562c24dbab08ff1
ARG POSTGRES_IMAGE=postgres:18.7-trixie@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579
# The version of the two images: three integers, nothing after them, released
# as the tag v<PKG_VERSION>. It is the images' own number and goes up with every
# release, whatever changed: pgRDF, the console, the base or the packaging.
ARG PKG_VERSION=0.6.45
# The pgRDF inside them.
ARG PGRDF_VERSION=0.6.44
# pgRDF's attested bundle, one artifact per architecture. The defaults name the
# pinned version by tag. The release workflow overrides both with the manifest
# digests it has just verified the attestation of (scripts/verify-upstream.sh),
# so what is built from is what was verified.
ARG PGRDF_BUNDLE_AMD64=ghcr.io/styk-tv/pgrdf-bundle:${PGRDF_VERSION}-pg18-amd64
ARG PGRDF_BUNDLE_ARM64=ghcr.io/styk-tv/pgrdf-bundle:${PGRDF_VERSION}-pg18-arm64
# The console: tag for the reader, index digest for the build.
ARG CONSOLE_VERSION=0.5.4
ARG CONSOLE_IMAGE=ghcr.io/styk-tv/pgrdf-console:${CONSOLE_VERSION}@sha256:fca753b091d8c306510560737b9b81277a5a53c14e01d7771794d609dda0c57d

ARG GIT_SHA=unknown
ARG IMAGE_VERSION=dev


# The supervisor (pgrdf only): a static program, no C library needed.
FROM --platform=$BUILDPLATFORM ${GOLANG_IMAGE} AS go_build
ARG TARGETARCH
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -trimpath -ldflags='-s -w' -o /out/pgrdf-supervisor ./cmd/pgrdf-supervisor


# pgRDF: the attested extension bundle for this architecture.
# Not --platform=$BUILDPLATFORM, on purpose. The databases below are built on
# top of this stage, and the release publishes the very databases it tested by
# taking them from the build cache. The arm64 images are tested on an arm64
# machine and published from an amd64 one: with the build machine's platform in
# this stage the cache does not carry over, and the console's database is
# created anew (measured 2026-12-31), which the release then refuses.
FROM ${ORAS_IMAGE} AS pgrdf_fetch
ARG TARGETARCH
ARG PGRDF_VERSION
ARG PGRDF_BUNDLE_AMD64
ARG PGRDF_BUNDLE_ARM64
WORKDIR /work
RUN set -eux; \
  case "$TARGETARCH" in \
    amd64) ref="$PGRDF_BUNDLE_AMD64" ;; \
    arm64) ref="$PGRDF_BUNDLE_ARM64" ;; \
    *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
  esac; \
  /bin/oras pull --output /work "$ref"; \
  mkdir -p /out; \
  tar -xzf "pgrdf-${PGRDF_VERSION}-pg18-glibc-${TARGETARCH}.tar.gz" -C /out --strip-components=1; \
  test -s /out/lib/pgrdf.so; \
  test -s /out/share/extension/pgrdf.control; \
  test -s "/out/share/extension/pgrdf--${PGRDF_VERSION}.sql"


# ── PostgreSQL with pgRDF installed, in the official image. This stage is the
# workshop: it has a shell, initdb and every PostgreSQL file. The images below
# take out of it only what a running server needs.
# pgRDF requires PostgreSQL >= 18.7 (it does not load on 18.6), so the minor is
# pinned and the smoke asserts the running server's version.
FROM ${POSTGRES_IMAGE} AS postgres_build
ARG PGRDF_VERSION
COPY --from=pgrdf_fetch /out/lib/pgrdf.so /usr/lib/postgresql/18/lib/pgrdf.so
COPY --from=pgrdf_fetch /out/share/extension/ /usr/share/postgresql/18/extension/
# Stops the build, rather than the first start, if pgRDF cannot resolve a
# library on this base.
RUN set -eux; \
  f=/usr/lib/postgresql/18/lib/pgrdf.so; \
  if ldd "$f" | grep 'not found'; then echo "unresolved library for $f on this base" >&2; exit 1; fi; \
  if ! ldd "$f" | grep -q 'libc\.so\.6 => /'; then echo "ldd resolved no C library for $f: it gave no usable answer on this platform" >&2; exit 1; fi; \
  install -d -o postgres -g postgres /dbroot /dbroot/var /dbroot/var/lib /dbroot/var/lib/postgresql

# THE FILES A RUNNING SERVER NEEDS, and nothing else: the server program; the
# three loadable modules (pgRDF, and the two PostgreSQL installs into every
# database); the data files the server reads while it runs; the control and
# SQL files of the two extensions; one line each of passwd and group; and
# exactly the shared libraries those programs resolve to.
# Not here: initdb and what only initdb reads, psql, pg_isready, a shell.
RUN set -eux; \
  mkdir -p /out/etc /out/usr/lib/postgresql/18/bin /out/usr/lib/postgresql/18/lib /out/usr/share/postgresql/18/extension /out/var/lib /out/var/run; \
  install -d -o postgres -g postgres /out/var/lib/postgresql /out/var/run/postgresql; \
  cp -L /usr/lib/postgresql/18/bin/postgres /out/usr/lib/postgresql/18/bin/postgres; \
  for m in plpgsql dict_snowball pgrdf; do cp -L "/usr/lib/postgresql/18/lib/$m.so" "/out/usr/lib/postgresql/18/lib/$m.so"; done; \
  cp -a /usr/share/postgresql/18/timezonesets /out/usr/share/postgresql/18/timezonesets; \
  cp -a /usr/share/postgresql/18/tsearch_data /out/usr/share/postgresql/18/tsearch_data; \
  cp -L /usr/share/postgresql/18/extension/plpgsql.control /usr/share/postgresql/18/extension/plpgsql--*.sql /out/usr/share/postgresql/18/extension/; \
  cp -L /usr/share/postgresql/18/extension/pgrdf.control /usr/share/postgresql/18/extension/pgrdf--*.sql /out/usr/share/postgresql/18/extension/; \
  printf 'postgres:x:999:999:postgres:/var/lib/postgresql:/sbin/nologin\n' > /out/etc/passwd; \
  printf 'postgres:x:999:\n' > /out/etc/group; \
  for f in /usr/lib/postgresql/18/bin/postgres /usr/lib/postgresql/18/lib/plpgsql.so /usr/lib/postgresql/18/lib/dict_snowball.so /usr/lib/postgresql/18/lib/pgrdf.so; do \
    ldd "$f" | tr -s '[:space:]' '\n' | grep '^/' | sort -u | xargs -r -I '{}' cp --parents '{}' /out; \
  done

# THE DATABASE, created and configured here by PostgreSQL's own tools.
#
#   initdb --set …      writes each setting into postgresql.conf:
#                         listen_addresses          all interfaces (docker's -p decides who reaches them)
#                         unix_socket_directories   /var/run/postgresql
#                         shared_preload_libraries  pgrdf
#                         timezone, log_timezone    GMT, the zone PostgreSQL has built in (the
#                                                   image carries no time zone database)
#   --auth-local=trust  inside the container (the unix socket) the caller is trusted
#   --auth-host=…       over TCP a password is required (scram-sha-256); the line
#                       added to pg_hba.conf extends that from loopback to every
#                       address. No role has a password: none is baked in.
#   --builtin-locale=…  C.UTF-8, compiled into PostgreSQL, so the image needs no
#                       locale files. Text sorts by code point, as under C, but
#                       upper(), lower() and case-insensitive matching know all
#                       of Unicode. SPARQL's UCASE, LCASE and REGEX(…, "i") are
#                       built on them: under plain C they handle ASCII only.
#                       A database keeps its locale for life.
#   postgres --single   installs pgRDF in database `postgres`. By default it
#                       exits 0 even when a statement failed; exit_on_error
#                       makes a failed statement stop the build.
#
# The last lines read the result back and stop the build unless pgRDF is
# installed at the pinned version and the settings are in the file.
USER postgres
RUN set -eux; \
  d=/dbroot/var/lib/postgresql/data; \
  /usr/lib/postgresql/18/bin/initdb -D "$d" --username=postgres \
    --auth-local=trust --auth-host=scram-sha-256 \
    --locale=C --locale-provider=builtin --builtin-locale=C.UTF-8 --encoding=UTF8 \
    --set 'listen_addresses=*' \
    --set unix_socket_directories=/var/run/postgresql \
    --set shared_preload_libraries=pgrdf \
    --set timezone=GMT --set log_timezone=GMT; \
  echo 'host    all             all             all                     scram-sha-256' >> "$d/pg_hba.conf"; \
  echo 'CREATE EXTENSION pgrdf;' | /usr/lib/postgresql/18/bin/postgres --single -c exit_on_error=true -D "$d" postgres; \
  echo "SELECT 'pgrdf-installed=' || extversion FROM pg_extension WHERE extname = 'pgrdf';" \
    | /usr/lib/postgresql/18/bin/postgres --single -D "$d" postgres > /tmp/installed.txt; \
  grep -F "pgrdf-installed=${PGRDF_VERSION}\"" /tmp/installed.txt; \
  for s in "listen_addresses = '\*'" "unix_socket_directories = '/var/run/postgresql'" "shared_preload_libraries = pgrdf" "timezone = GMT" "log_timezone = GMT"; do \
    grep -q "^$s" "$d/postgresql.conf" || { echo "postgresql.conf does not carry: $s" >&2; exit 1; }; \
  done; \
  test ! -e "$d/postmaster.pid"


# ── The console: one binary at /pgrdf-console, a CA bundle, a home folder.
FROM ${CONSOLE_IMAGE} AS console_source


# ── The database of the image with the console: pgrdf-core's database plus
# the console's read-only role (docker/console-role.sql). Also computed here:
# any shared library the console resolves to that PostgreSQL with pgRDF does
# not already bring (usually none: it needs libc, libm and libgcc_s).
FROM postgres_build AS console_db
COPY docker/console-role.sql /tmp/console-role.sql
COPY --from=console_source /pgrdf-console /tmp/pgrdf-console
USER root
RUN set -eux; \
  mkdir -p /extra; \
  f=/tmp/pgrdf-console; \
  if ldd "$f" | grep 'not found'; then echo "unresolved library for the console on this base" >&2; exit 1; fi; \
  if ! ldd "$f" | grep -q 'libc\.so\.6 => /'; then echo "ldd resolved no C library for the console: it gave no usable answer on this platform" >&2; exit 1; fi; \
  ldd "$f" | tr -s '[:space:]' '\n' | grep '^/' | sort -u | while read -r lib; do \
    [ -e "/out$lib" ] || cp --parents "$lib" /extra; \
  done
USER postgres
RUN set -eux; \
  d=/dbroot/var/lib/postgresql/data; \
  /usr/lib/postgresql/18/bin/postgres --single -c exit_on_error=true -D "$d" postgres < /tmp/console-role.sql; \
  echo "SELECT 'console-role=' || rolname || ',login=' || rolcanlogin || ',member=' || pg_has_role(rolname, 'pg_read_all_data', 'MEMBER') FROM pg_roles WHERE rolname = 'pgrdf_mcp__pgrdf';" \
    | /usr/lib/postgresql/18/bin/postgres --single -D "$d" postgres > /tmp/role.txt; \
  grep -F 'console-role=pgrdf_mcp__pgrdf,login=true,member=true"' /tmp/role.txt; \
  test ! -e "$d/postmaster.pid"


# ════════════════════════════ pgrdf-core ════════════════════════════
FROM scratch AS core
ARG GIT_SHA
ARG IMAGE_VERSION
ARG PGRDF_VERSION
LABEL org.opencontainers.image.revision="${GIT_SHA}"
LABEL org.opencontainers.image.source="https://github.com/styk-tv/pgrdf-pkg"
LABEL org.opencontainers.image.version="${IMAGE_VERSION}"
LABEL org.opencontainers.image.title="pgrdf-core"
LABEL org.opencontainers.image.description="PostgreSQL 18 with the pgRDF extension installed and loaded. One port, 5432. No console, no MCP."
LABEL tv.styk.pgrdf.version="${PGRDF_VERSION}"

# Layer 1: PostgreSQL 18 and pgRDF, files only.
COPY --from=postgres_build /out/ /
# Layer 2: the database the build created.
COPY --from=postgres_build /dbroot/ /

# PostgreSQL does not run as root, and nothing here needs root.
USER 999:999
ENV PGDATA=/var/lib/postgresql/data

# WHO MAY REACH POSTGRESQL. Over TCP a password is required (scram-sha-256)
# and no role has one, so nobody logs in from outside the container until the
# postgres role is given a password (README, "A password"). No password is
# baked into this image.

EXPOSE 5432
# A named volume mounted here receives the image's database the first time it
# is used; an empty folder mounted here hides it and PostgreSQL will not start.
VOLUME ["/var/lib/postgresql/data"]
# SIGINT is PostgreSQL's "fast shutdown": sessions are ended and the server
# stops cleanly, without waiting for clients.
STOPSIGNAL SIGINT

ENTRYPOINT ["/usr/lib/postgresql/18/bin/postgres"]


# ══════════════════════════════ pgrdf ══════════════════════════════
# The same first layer as pgrdf-core, its own database, the console, and the
# supervisor that runs the two.
FROM scratch AS pgrdf
ARG GIT_SHA
ARG IMAGE_VERSION
ARG PGRDF_VERSION
ARG CONSOLE_VERSION
LABEL org.opencontainers.image.revision="${GIT_SHA}"
LABEL org.opencontainers.image.source="https://github.com/styk-tv/pgrdf-pkg"
LABEL org.opencontainers.image.version="${IMAGE_VERSION}"
LABEL org.opencontainers.image.title="pgrdf"
LABEL org.opencontainers.image.description="PostgreSQL 18 with pgRDF and the pgRDF console in one container: the console's UI, /api and /mcp on port 3303, already connected to the database. Read-only by default."
LABEL tv.styk.pgrdf.version="${PGRDF_VERSION}"
LABEL tv.styk.pgrdf.console.version="${CONSOLE_VERSION}"

# Layer 1: PostgreSQL 18 and pgRDF, files only: pgrdf-core's first layer.
COPY --from=postgres_build /out/ /
# Layer 2: the database, with the console's role.
COPY --from=console_db /dbroot/ /
# Any library the console needs beyond layer 1 (usually none).
COPY --from=console_db /extra/ /
# This repo's supervisor: starts PostgreSQL and the console, and stops the
# container when either ends.
COPY --from=go_build /out/pgrdf-supervisor /usr/local/bin/pgrdf-supervisor
# THE CONSOLE, its own layer: the one binary, byte for byte as its attested
# image ships it.
COPY --from=console_source /pgrdf-console /usr/local/bin/pgrdf-console
# What the console's own image carries beside the binary: the CA bundle (for
# the https fetches it can be asked to make) and the home folder its backups
# go to. The console runs as the user PostgreSQL runs as: nothing in this
# image is root, so nothing in it can change user.
COPY --from=console_source /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=console_source --chown=999:999 /home/nonroot/ /home/nonroot/

# Nothing runs as root: the supervisor, PostgreSQL and the console are all
# this user, and the supervisor refuses to start as uid 0.
USER 999:999
ENV PGDATA=/var/lib/postgresql/data
ENV HOME=/home/nonroot

# WHEN POSTGRESQL OR THE CONSOLE ENDS without having been asked to:
#   stop      the other is stopped and the container ends, non-zero. Nothing
#             is hidden from whatever watches the container.
#   restart   the one that ended is started again; the container stays.
# Any other value stops the start.
ENV SUPERVISOR_ON_EXIT=stop

# THE CONSOLE'S SETTINGS: its own variable names, unchanged.
# The role it connects as is pgrdf_mcp__<PGRDF_INSTANCE>; the build created
# exactly that one, so changing PGRDF_INSTANCE means creating the role too.
ENV PGRDF_INSTANCE=pgrdf
ENV PGRDF_DOOR=pgrdf
# The unix socket: inside the container, where pg_hba.conf trusts the caller.
ENV PGRDF_HOST=/var/run/postgresql
ENV PGRDF_PORT=5432
ENV PGRDF_DB=postgres
# Read-only, and reachable through `docker run -p`: the console refuses to
# listen beyond loopback unless it cannot write (this pair) or logins are on.
ENV PGRDF_POSTURE=read-only
ENV CONSOLE_ALLOW_REMOTE=1
ENV HOST=0.0.0.0
ENV PORT=3303
# /mcp is served from the start. `-e CONSOLE_MCP=off` starts with it off (503).
ENV CONSOLE_MCP=on
# The address the console prints and shows for /mcp. Set it to the address
# people actually use when the port is mapped elsewhere.
ENV CONSOLE_PUBLIC_URL=http://localhost:3303
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

EXPOSE 5432 3303
VOLUME ["/var/lib/postgresql/data"]
# The supervisor is this container's main process. On SIGTERM it stops
# PostgreSQL (fast shutdown) and the console, and exits 0.
STOPSIGNAL SIGTERM
# Liveness of the console only: it says the console answers, not that the
# database does. GET /api/door reports the database.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["/usr/local/bin/pgrdf-console", "--health"]

ENTRYPOINT ["/usr/local/bin/pgrdf-supervisor"]
