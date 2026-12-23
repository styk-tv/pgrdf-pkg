# syntax=docker/dockerfile:1.7

# pgrdf-pkg — two images from one file.
#
#   pgrdf-core   PostgreSQL 18 with pgRDF. One port: 5432. No console, no MCP.
#   pgrdf        pgrdf-core plus the pgRDF console as its own layers: the UI,
#                /api and /mcp on port 3303, already connected to the database.
#
#   docker run -d --name pgrdf -p 127.0.0.1:3303:3303 ghcr.io/styk-tv/pgrdf
#   docker run -d --name pgrdf-core -e POSTGRES_PASSWORD=... -p 127.0.0.1:5432:5432 ghcr.io/styk-tv/pgrdf-core
#
# Nothing upstream is compiled here. PostgreSQL comes from the official image,
# pgRDF from its attested bundle, the console from its own attested image. The
# only code built here is this repo's two small Go programs.

# ── THE PINS ── every version and digest this repo consumes is written once,
# here. scripts/lib/pins.sh reads these lines; nothing else repeats them.
#
# Base images are pinned BY DIGEST, tag kept for the reader. A tag is not a
# pin: postgres:18.7-trixie is rebuilt in place when Debian updates a package
# (measured 2026-12-23: two pulls of that one tag differed in libc6, openssl
# and zstd). The release workflow builds each image twice (once to smoke it,
# once to publish it) and refuses to publish unless the two are identical file
# by file, which a base that moved between the builds would fail.
ARG GOLANG_IMAGE=golang:1.24-trixie@sha256:5835f052b784aa39f2fe9070def3568605c8bc3fcd810f10402066348b61e716
ARG ORAS_IMAGE=ghcr.io/oras-project/oras:v1.2.2@sha256:cd549d80c4aa89638aea5964a3cd8193a6dd8abf939a43b5d562c24dbab08ff1
ARG POSTGRES_IMAGE=postgres:18.7-trixie@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579
# pgRDF. The images are versioned after it: tag v<PGRDF_VERSION>, with
# -<PKG_REVISION> appended when the same pgRDF is packaged again (a new
# console, a new base).
ARG PGRDF_VERSION=0.6.44
ARG PKG_REVISION=1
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


FROM --platform=$BUILDPLATFORM ${GOLANG_IMAGE} AS go_build
ARG TARGETARCH
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -trimpath -ldflags='-s -w' -o /out/pgrdf-pg-launcher ./cmd/pgrdf-pg-launcher \
 && CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -trimpath -ldflags='-s -w' -o /out/pgrdf-supervisor ./cmd/pgrdf-supervisor


# pgRDF: the attested extension bundle for this architecture.
FROM --platform=$BUILDPLATFORM ${ORAS_IMAGE} AS pgrdf_fetch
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


# The console: one binary at /pgrdf-console, a CA bundle, and its home folder.
FROM ${CONSOLE_IMAGE} AS console_source


# PostgreSQL: the server, initdb, and the two client programs a person needs
# to load data and check the server from inside the container (psql,
# pg_isready), with exactly the shared libraries they and pgRDF resolve to.
# pgRDF requires PostgreSQL >= 18.7 (it does not load on 18.6), so the minor is
# pinned and the smoke asserts the running server's version.
# The xterm terminal descriptions are for psql's line editor under
# `docker exec -it`. The last RUN stops the build, rather than the first
# start, if pgRDF cannot resolve a library on this base.
FROM ${POSTGRES_IMAGE} AS postgres_source
RUN set -eux; \
  mkdir -p /out/bin /out/etc /out/usr/lib/postgresql/18/bin /out/usr/lib/postgresql/18/lib /out/usr/share/postgresql /out/usr/share/postgresql/18/extension /out/usr/share/postgresql/18/tsearch_data /out/usr/share/postgresql/18/timezonesets /out/var/lib/postgresql /out/var/run/postgresql; \
  cp -L /bin/sh /out/bin/sh; \
  for b in postgres initdb psql pg_isready; do cp -L "/usr/lib/postgresql/18/bin/$b" "/out/usr/lib/postgresql/18/bin/$b"; done; \
  cp -L /usr/lib/postgresql/18/lib/dict_snowball.so /out/usr/lib/postgresql/18/lib/dict_snowball.so; \
  cp -L /usr/lib/postgresql/18/lib/plpgsql.so /out/usr/lib/postgresql/18/lib/plpgsql.so; \
  cp -L /usr/share/postgresql/18/catalog_version /out/usr/share/postgresql/18/catalog_version; \
  cp -L /usr/share/postgresql/18/errcodes.txt /out/usr/share/postgresql/18/errcodes.txt; \
  cp -L /usr/share/postgresql/18/postgres.bki /out/usr/share/postgresql/18/postgres.bki; \
  cp -L /usr/share/postgresql/18/information_schema.sql /out/usr/share/postgresql/18/information_schema.sql; \
  cp -L /usr/share/postgresql/18/snowball_create.sql /out/usr/share/postgresql/18/snowball_create.sql; \
  cp -L /usr/share/postgresql/18/sql_features.txt /out/usr/share/postgresql/18/sql_features.txt; \
  cp -L /usr/share/postgresql/18/system_functions.sql /out/usr/share/postgresql/18/system_functions.sql; \
  cp -L /usr/share/postgresql/18/system_views.sql /out/usr/share/postgresql/18/system_views.sql; \
  cp -L /usr/share/postgresql/18/system_constraints.sql /out/usr/share/postgresql/18/system_constraints.sql; \
  cp -a /usr/share/postgresql/18/tsearch_data/. /out/usr/share/postgresql/18/tsearch_data/; \
  cp -a /usr/share/postgresql/18/timezonesets/. /out/usr/share/postgresql/18/timezonesets/; \
  cp -L /usr/share/postgresql/postgresql.conf.sample /out/usr/share/postgresql/postgresql.conf.sample; \
  cp -L /usr/share/postgresql/18/postgresql.conf.sample /out/usr/share/postgresql/18/postgresql.conf.sample; \
  cp -L /usr/share/postgresql/18/pg_hba.conf.sample /out/usr/share/postgresql/18/pg_hba.conf.sample; \
  cp -L /usr/share/postgresql/18/pg_ident.conf.sample /out/usr/share/postgresql/18/pg_ident.conf.sample; \
  cp -L /usr/share/postgresql/18/pg_service.conf.sample /out/usr/share/postgresql/18/pg_service.conf.sample; \
  cp -L /usr/share/postgresql/18/psqlrc.sample /out/usr/share/postgresql/18/psqlrc.sample; \
  cp -L /usr/share/postgresql/18/extension/plpgsql.control /out/usr/share/postgresql/18/extension/plpgsql.control; \
  cp -L /usr/share/postgresql/18/extension/plpgsql--*.sql /out/usr/share/postgresql/18/extension/; \
  printf 'root:x:0:0:root:/root:/bin/sh\npostgres:x:999:999:postgres:/var/lib/postgresql:/bin/sh\n' > /out/etc/passwd; \
  printf 'root:x:0:\npostgres:x:999:\n' > /out/etc/group; \
  for f in /usr/lib/postgresql/18/bin/postgres /usr/lib/postgresql/18/bin/initdb /usr/lib/postgresql/18/bin/psql /usr/lib/postgresql/18/bin/pg_isready /usr/lib/postgresql/18/lib/plpgsql.so /usr/lib/postgresql/18/lib/dict_snowball.so; do \
    ldd "$f" | tr -s '[:space:]' '\n' | grep '^/' | sort -u | xargs -r -I '{}' cp --parents '{}' /out; \
  done; \
  for t in xterm xterm-256color; do \
    f="$(find /usr/share/terminfo /lib/terminfo -name "$t" 2>/dev/null | head -1)"; \
    [ -z "$f" ] || cp --parents "$f" /out; \
  done
COPY --from=pgrdf_fetch /out/lib/pgrdf.so /out/usr/lib/postgresql/18/lib/pgrdf.so
COPY --from=pgrdf_fetch /out/share/extension/ /out/usr/share/postgresql/18/extension/
RUN set -eux; \
  f=/out/usr/lib/postgresql/18/lib/pgrdf.so; \
  ldd "$f" | tr -s '[:space:]' '\n' | grep '^/' | sort -u | xargs -r -I '{}' cp --parents '{}' /out; \
  if ldd "$f" | grep 'not found'; then echo "unresolved library for $f on this base" >&2; exit 1; fi; \
  if ! ldd "$f" | grep -q 'libc\.so\.6 => /'; then echo "ldd resolved no C library for $f: it gave no usable answer on this platform" >&2; exit 1; fi


# What the console needs that pgrdf-core does not already carry: any shared
# library its binary resolves to that is not in /out yet, and a passwd and
# group file that also name the user it runs as. Usually no library at all:
# the console needs libc, libm and libgcc_s, and PostgreSQL with pgRDF brings
# all three. Computed here so that stays true by measurement.
FROM postgres_source AS console_extra
COPY --from=console_source /pgrdf-console /tmp/pgrdf-console
RUN set -eux; \
  mkdir -p /extra/etc; \
  f=/tmp/pgrdf-console; \
  if ldd "$f" | grep 'not found'; then echo "unresolved library for the console on this base" >&2; exit 1; fi; \
  if ! ldd "$f" | grep -q 'libc\.so\.6 => /'; then echo "ldd resolved no C library for the console: it gave no usable answer on this platform" >&2; exit 1; fi; \
  ldd "$f" | tr -s '[:space:]' '\n' | grep '^/' | sort -u | while read -r lib; do \
    [ -e "/out$lib" ] || cp --parents "$lib" /extra; \
  done; \
  cat /out/etc/passwd > /extra/etc/passwd; \
  printf 'console:x:65532:65532:pgrdf-console:/home/nonroot:/bin/false\n' >> /extra/etc/passwd; \
  cat /out/etc/group > /extra/etc/group; \
  printf 'console:x:65532:\n' >> /extra/etc/group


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

# Layer 1: PostgreSQL 18 with pgRDF installed (files only; nothing runs yet).
COPY --from=postgres_source /out/ /
# Layer 2: this repo's launcher.
COPY --from=go_build /out/pgrdf-pg-launcher /usr/local/bin/pgrdf-pg-launcher
# Layer 3: first-start SQL.
COPY docker/init-core.sql /etc/pgrdf/init.sql

ENV PATH=/usr/local/bin:/usr/lib/postgresql/18/bin:/usr/bin:/bin
ENV PGDATA=/var/lib/postgresql/data
ENV PGRDF_PKG_SHARED_PRELOAD_LIBRARIES=pgrdf
ENV PGRDF_PKG_INITDB_SQL_FILE=/etc/pgrdf/init.sql
# psql inside the container: connect as postgres to database postgres, and no
# pager or history file (this image has neither `more` nor a home for root).
ENV PGUSER=postgres
ENV PGDATABASE=postgres
ENV PSQL_PAGER=""
ENV PSQL_HISTORY=/dev/null

# WHO MAY REACH POSTGRESQL. Inside the container (the unix socket and
# loopback) PostgreSQL trusts the caller: that is how `docker exec -it <name>
# psql` works. From OUTSIDE the container a password is required
# (scram-sha-256), and the postgres role has none until POSTGRES_PASSWORD is
# given at first start. No password is baked into this image.
# POSTGRES_HOST_AUTH_METHOD=reject or =trust changes the rule for outside
# callers; any other value stops the first start before a database is created.

EXPOSE 5432
VOLUME ["/var/lib/postgresql/data"]
# PostgreSQL is this container's main process. SIGINT is its "fast shutdown":
# sessions are ended and the server stops cleanly, without waiting for clients.
STOPSIGNAL SIGINT
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/usr/lib/postgresql/18/bin/pg_isready", "-q", "-h", "/var/run/postgresql"]

ENTRYPOINT ["/usr/local/bin/pgrdf-pg-launcher"]


# ══════════════════════════════ pgrdf ══════════════════════════════
# pgrdf-core, and on top of it the console. Every layer of pgrdf-core is a
# layer of this image, unchanged.
FROM core AS pgrdf
ARG CONSOLE_VERSION
LABEL org.opencontainers.image.title="pgrdf"
LABEL org.opencontainers.image.description="PostgreSQL 18 with pgRDF and the pgRDF console in one container: the console's UI, /api and /mcp on port 3303, already connected to the database. Read-only by default."
LABEL tv.styk.pgrdf.console.version="${CONSOLE_VERSION}"

# The user the console runs as, and any library it needs beyond pgrdf-core's.
COPY --from=console_extra /extra/ /
# This repo's supervisor: starts PostgreSQL and the console, stops both when
# either exits.
COPY --from=go_build /out/pgrdf-supervisor /usr/local/bin/pgrdf-supervisor
# THE CONSOLE, its own layer: the one binary, byte for byte as its attested
# image ships it.
COPY --from=console_source /pgrdf-console /usr/local/bin/pgrdf-console
# What the console's own image carries beside the binary: the CA bundle (for
# the https fetches it can be asked to make) and the home folder its backups
# go to, owned by the user it runs as.
COPY --from=console_source /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=console_source --chown=65532:65532 /home/nonroot/ /home/nonroot/
# First-start SQL: pgrdf-core's, plus the console's read-only role.
COPY docker/init-pgrdf.sql /etc/pgrdf/init.sql

# THE CONSOLE'S SETTINGS: its own variable names, unchanged.
# The role it connects as is pgrdf_mcp__<PGRDF_INSTANCE>; init.sql creates
# exactly that one, so changing PGRDF_INSTANCE means creating the role too.
ENV PGRDF_INSTANCE=pgrdf
ENV PGRDF_DOOR=pgrdf
ENV PGRDF_HOST=127.0.0.1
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

EXPOSE 3303
# The supervisor is this container's main process; it stops both programs on
# SIGTERM.
STOPSIGNAL SIGTERM
# Liveness of the console only: it says the console answers, not that the
# database does. GET /api/door reports the database.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["/usr/local/bin/pgrdf-console", "--health"]

ENTRYPOINT ["/usr/local/bin/pgrdf-supervisor"]
