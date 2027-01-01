# pgrdf

[pgRDF](https://github.com/styk-tv/pgRDF) — RDF, SPARQL, SHACL and OWL 2 RL inside PostgreSQL — packaged as two container images. Both are public, for `linux/amd64` and `linux/arm64`; no login is needed to pull them.

| Image | What is in it | Ports |
|---|---|---|
| **`ghcr.io/styk-tv/pgrdf`** | PostgreSQL 18, pgRDF, and the [pgRDF console](https://github.com/styk-tv/pgrdf-web-console): a web UI and an MCP endpoint, already connected to the database | `3303` (console, `/api`, `/mcp`), `5432` |
| **`ghcr.io/styk-tv/pgrdf-core`** | PostgreSQL 18 and pgRDF, nothing else. No UI, no MCP | `5432` |

The database is created and configured when the image is built, with PostgreSQL's own tools, and ships inside the image; nothing prepares anything at start. `pgrdf-core` contains no helper program: its entry point is `postgres` itself. `pgrdf` has two programs to run, so its entry point is a small supervisor that starts both. Nothing in either image runs as root. The two images share their first layer: PostgreSQL with pgRDF.

**Current release: `v0.6.45`** — pgRDF 0.6.44 · PostgreSQL 18.7 · console 0.5.4.

## pgrdf: the database with its console

```bash
docker run -d --name pgrdf -p 127.0.0.1:3303:3303 ghcr.io/styk-tv/pgrdf
```

A few seconds later:

| What | Where |
|---|---|
| The console: browse graphs, run SPARQL | <http://localhost:3303> |
| The same database for agents (MCP, streamable HTTP) | `http://localhost:3303/mcp` |
| Is the database connected? | `curl http://localhost:3303/api/door` answers `"outcome":"result"` |

Add it to an MCP client, for example Claude Code:

```bash
claude mcp add --transport http pgrdf http://localhost:3303/mcp
```

**If PostgreSQL or the console ends by itself, the container stops**, with a non-zero status, after shutting the other one down cleanly. Nothing is restarted behind your back: Docker's restart policy (`--restart unless-stopped`) or your orchestrator decides what happens next. To have the one that ended started again inside the running container instead, set `-e SUPERVISOR_ON_EXIT=restart`.

**Keep fewer than six console tabs open in one browser.** With console 0.5.4 each open tab holds a connection, and a browser allows six per site: in the sixth tab reads wait for ever. Closing a tab frees the others at once.

## pgrdf-core: the database alone

PostgreSQL accepts no login from outside the container until the `postgres` role has a password, and none is built in. Set one, once, on the volume that will hold the data; then start the server on that volume:

```bash
echo "ALTER ROLE postgres PASSWORD 'choose-one'" | docker run --rm -i \
  -v pgrdf-data:/var/lib/postgresql/data ghcr.io/styk-tv/pgrdf-core --single postgres

docker run -d --name pgrdf-core -p 127.0.0.1:5432:5432 \
  -v pgrdf-data:/var/lib/postgresql/data ghcr.io/styk-tv/pgrdf-core
```

The first command is PostgreSQL's single-user mode: it works on a volume no server is running on. Connect with any PostgreSQL client:

```bash
psql "postgresql://postgres:choose-one@localhost:5432/postgres" -c "SELECT pgrdf.version()"
```

pgRDF is installed and preloaded; there is nothing to install. To change the password later, connect and run `ALTER ROLE postgres PASSWORD '…'`.

## Loading data

The images carry no client, so data goes in through port 5432 from any PostgreSQL client, as the `postgres` role. The console only reads. For `pgrdf`, set a password on its volume first, then publish the port too:

```bash
echo "ALTER ROLE postgres PASSWORD 'choose-one'" | docker run --rm -i \
  -v pgrdf-data:/var/lib/postgresql/data \
  --entrypoint /usr/lib/postgresql/18/bin/postgres ghcr.io/styk-tv/pgrdf --single postgres

docker run -d --name pgrdf -p 127.0.0.1:3303:3303 -p 127.0.0.1:5432:5432 \
  -v pgrdf-data:/var/lib/postgresql/data ghcr.io/styk-tv/pgrdf
```

Use the `pgrdf` image for that first command, not `pgrdf-core`: the volume receives the database of the image that first uses it, and only `pgrdf`'s holds the console's role. Then:

```bash
psql "postgresql://postgres:choose-one@localhost:5432/postgres" <<'SQL'
SELECT pgrdf.add_graph('http://example.org/people');
SELECT pgrdf.parse_turtle($$
@prefix ex:   <http://example.org/> .
@prefix foaf: <http://xmlns.com/foaf/0.1/> .
ex:alice a ex:Engineer ; foaf:name "Alice" ; foaf:knows ex:bob .
ex:bob   a ex:Manager  ; foaf:name "Bob" .
$$, pgrdf.graph_id('http://example.org/people'));
SQL
```

Query it in SQL:

```bash
psql "postgresql://postgres:choose-one@localhost:5432/postgres" -c "SELECT * FROM pgrdf.sparql('SELECT ?name WHERE { GRAPH <http://example.org/people> { ?s <http://xmlns.com/foaf/0.1/name> ?name } }')"
```

In `pgrdf`, reload the console: the graph is listed with its triples, and `/mcp` answers queries over it.

Two things to know about pgRDF 0.6.44 when you load more than a sample:

- After the first large load, run `ANALYZE pgrdf._pgrdf_dictionary`. Without it, exporting a whole graph can be very slow ([pgRDF #186](https://github.com/styk-tv/pgRDF/issues/186)).
- With thousands of graphs, SHACL validation can stop with `out of shared memory`. Start the container with a higher `-c max_locks_per_transaction` (PostgreSQL's default is 64).

## Keeping data

Use a named volume: `-v pgrdf-data:/var/lib/postgresql/data`. Docker copies the image's database into a new named volume the first time it is used; after that the volume is the database. Without a volume the data goes away with the container.

**An empty folder does not work.** The database is part of the image. A host folder (`-v /some/dir:/var/lib/postgresql/data`) or an empty Kubernetes volume mounted at that path hides it, and PostgreSQL stops with `could not access the server configuration file`. Nothing in the image creates a database at start.

## Who can reach what

- **PostgreSQL is closed to the network until you give it a password.** Over TCP it requires one (scram-sha-256), and no role has one until you set it (above). Over the unix socket inside the container it trusts the caller; that is how the console connects, and nothing else is in the container.
- **The console has no login, and it can read every table in the database.** It connects as its own role (`pgrdf_mcp__pgrdf`), which holds no write privilege on any pgRDF table — PostgreSQL itself refuses a write, whatever asks for it — but is granted `pg_read_all_data` so it can list every graph. That is why the commands above publish ports on `127.0.0.1` only. Drop the `127.0.0.1:` and anyone who can reach the machine can read the database through the console.
- The console answers only to host names it was told about: `localhost` and `127.0.0.1` out of the box. To reach it under another name, set `CONSOLE_ALLOWED_HOSTS` and `CONSOLE_PUBLIC_URL` (below). This check stops a web page from reaching the console through your browser; it is not a login.
- **Nothing runs as root.** PostgreSQL runs as uid 999, and in `pgrdf` so do the supervisor and the console. Started with `--user 0`, `pgrdf` refuses to start.

## Settings

**PostgreSQL.** Whatever follows the image name goes to `postgres`, in both images, so every PostgreSQL option works as written in its manual:

```bash
docker run -d … ghcr.io/styk-tv/pgrdf-core -c max_connections=200 -c shared_buffers=1GB
```

`ALTER SYSTEM` works too, and is kept in the volume. The settings the build wrote are in `postgresql.conf` inside the database: `listen_addresses = '*'`, `shared_preload_libraries` (pgRDF), `unix_socket_directories = '/var/run/postgresql'`, and `timezone = GMT`.

**`pgrdf` only**, with `docker run -e`:

| Variable | Default | What it does |
|---|---|---|
| `SUPERVISOR_ON_EXIT` | `stop` | What happens when PostgreSQL or the console ends by itself. `stop`: the other is shut down and the container ends, non-zero. `restart`: the one that ended is started again after 5 seconds and the container stays. Any other value stops the start. |
| `CONSOLE_MCP` | `on` | `off` starts with `/mcp` answering `503`; the console itself keeps working. |
| `CONSOLE_PUBLIC_URL` | `http://localhost:3303` | The address the console shows for `/mcp`. Set it when you map another port or use another host name. |
| `CONSOLE_ALLOWED_HOSTS` | — | Extra host names the console answers to, e.g. `myhost.lan`. |

## What is deliberately not in the images

- **No shell, no `psql`, no `pg_isready`, no `initdb`.** `docker exec` has nothing useful to run; use a client from outside.
- **No health check in `pgrdf-core`**: it carries no program that could run one. `pgrdf` has one, the console's own.
- **No time zone database.** The server runs in GMT, and named zones (`SET timezone = 'Europe/Paris'`) are not available.
- **One database for everyone.** Every container starts from the database the build created, so all of them report the same PostgreSQL system identifier. That matters only if you replicate or back up with tools that tell clusters apart by it.

## Versions

The images have their own version, three numbers, and it goes up with every release: for a newer pgRDF, a newer console, a PostgreSQL patch or a change to the packaging. So it is not always the version of the pgRDF inside: `v0.6.45` carries pgRDF 0.6.44. A version tag never moves; `latest` names the newest release. Both images are always released together under the same version.

What a given image carries is on its labels (`docker inspect`): `tv.styk.pgrdf.version`, and on `pgrdf` also `tv.styk.pgrdf.console.version`.

**Coming from `v0.6.44-2`.** `v0.6.45` is the same release under a plain version number; its volumes work unchanged. No later version has a suffix.

**Coming from `v0.6.44`.** That release started PostgreSQL through a launcher program and read `POSTGRES_PASSWORD` and `POSTGRES_HOST_AUTH_METHOD`; both variables are now ignored, and its supervisor ran as root, which this one does not. A volume it created still starts, in both images, and keeps its data and password, but pgRDF is not preloaded on it until you say so once, with the container stopped:

```bash
echo "ALTER SYSTEM SET shared_preload_libraries = 'pgrdf'" | docker run --rm -i \
  -v pgrdf-data:/var/lib/postgresql/data \
  --entrypoint /usr/lib/postgresql/18/bin/postgres ghcr.io/styk-tv/pgrdf --single postgres
```

For a `pgrdf-core` volume, name `ghcr.io/styk-tv/pgrdf-core` instead.

One thing a `v0.6.44` volume cannot gain: SPARQL's `UCASE`, `LCASE` and `REGEX(…, "i")` handle only ASCII letters in it (`UCASE("élan")` gives `éLAN`). A database keeps the locale it was created with, so to have them right for every letter, load the data into a new volume.

## Verify what you pulled

Both images carry SLSA Build Provenance v1, signed by this repository's release workflow:

```bash
gh attestation verify oci://ghcr.io/styk-tv/pgrdf:v0.6.45 --repo styk-tv/pgrdf-pkg
gh attestation verify oci://ghcr.io/styk-tv/pgrdf-core:v0.6.45 --repo styk-tv/pgrdf-pkg
```

## How the images are made

Nothing upstream is compiled here. PostgreSQL comes from the official image (pinned by digest), pgRDF from its attested release bundle, and the console from its own attested image, added byte for byte as that image ships it.

The build does what a first start usually does, with PostgreSQL's own tools: `initdb` creates the database and writes the settings (`--set`), and `postgres --single` installs pgRDF and, for `pgrdf`, creates the console's read-only role. The images then take only what a running server needs: the `postgres` program, pgRDF, the libraries they resolve to, and the database.

The only code built in this repository is [one small Go program](./cmd/pgrdf-supervisor/), present in `pgrdf` only: the supervisor that starts PostgreSQL and the console and ties their lifetimes together.

Every version and digest is written once, at the top of the [`Dockerfile`](./Dockerfile). The [release workflow](./.github/workflows/release.yml):

1. verifies pgRDF's and the console's attestations against their own repositories;
2. builds both images and tests them on amd64 and on arm64 ([`scripts/smoke-core.sh`](./scripts/smoke-core.sh), [`scripts/smoke-pgrdf.sh`](./scripts/smoke-pgrdf.sh));
3. publishes both by digest, compares each published architecture file by file with the image it tested, and checks that the two share their first layer;
4. attests both, and only then moves the version tag and `latest`;
5. pulls both with no credentials and tests them again.

To build and test on your own machine:

```bash
bash scripts/build-local.sh          # pgrdf-core:local and pgrdf:local
bash scripts/smoke-core.sh pgrdf-core:local
bash scripts/smoke-pgrdf.sh pgrdf:local
```
