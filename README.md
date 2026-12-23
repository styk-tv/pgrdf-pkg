# pgrdf

[pgRDF](https://github.com/styk-tv/pgRDF) — RDF, SPARQL, SHACL and OWL 2 RL inside PostgreSQL — packaged as two container images. Both are public, for `linux/amd64` and `linux/arm64`; no login is needed to pull them.

| Image | What is in it | Ports |
|---|---|---|
| **`ghcr.io/styk-tv/pgrdf`** | PostgreSQL 18, pgRDF, and the [pgRDF console](https://github.com/styk-tv/pgrdf-web-console): a web UI and an MCP endpoint, already connected to the database | `3303` (console, `/api`, `/mcp`), `5432` |
| **`ghcr.io/styk-tv/pgrdf-core`** | PostgreSQL 18 and pgRDF, nothing else. No UI, no MCP | `5432` |

`pgrdf` is `pgrdf-core` with the console added as layers on top, so the two share everything below the console.

**Current release: `v0.6.44`** — pgRDF 0.6.44 · PostgreSQL 18.7 · console 0.5.4.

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

## pgrdf-core: the database alone

```bash
docker run -d --name pgrdf-core -e POSTGRES_PASSWORD=choose-one \
  -p 127.0.0.1:5432:5432 ghcr.io/styk-tv/pgrdf-core
```

Connect with any PostgreSQL client:

```bash
psql "postgresql://postgres:choose-one@localhost:5432/postgres" -c "SELECT pgrdf.version()"
```

The extension is created and preloaded at first start; there is nothing to install.

## Loading data

`psql` is in both images. The console in `pgrdf` only reads, so data goes in this way for both (replace `pgrdf` with `pgrdf-core` for the other container):

```bash
docker exec -i pgrdf psql <<'SQL'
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
docker exec pgrdf psql -c "SELECT * FROM pgrdf.sparql('SELECT ?name WHERE { GRAPH <http://example.org/people> { ?s <http://xmlns.com/foaf/0.1/name> ?name } }')"
```

In `pgrdf`, reload the console: the graph is listed with its triples, and `/mcp` answers queries over it. `docker exec -it pgrdf psql` opens an interactive session as the `postgres` superuser.

**Keeping data.** Add `-v pgrdf-data:/var/lib/postgresql/data` to the run command; without a volume the data goes away with the container.

## Who can reach what

- **PostgreSQL is closed to the network until you give it a password.** Inside the container it trusts the caller (that is how `docker exec … psql` and the console connect). From outside it requires a password, and the `postgres` role has none unless you pass `POSTGRES_PASSWORD` at first start. No password is baked into either image.
- **The console has no login, and it can read every table in the database.** It connects as its own role (`pgrdf_mcp__pgrdf`), which holds no write privilege on any pgRDF table — PostgreSQL itself refuses a write, whatever asks for it — but is granted `pg_read_all_data` so it can list every graph. That is why the commands above publish ports on `127.0.0.1` only. Drop the `127.0.0.1:` and anyone who can reach the machine can read the database through the console.
- The console answers only to host names it was told about: `localhost` and `127.0.0.1` out of the box. To reach it under another name, set `CONSOLE_ALLOWED_HOSTS` and `CONSOLE_PUBLIC_URL` (below). This check stops a web page from reaching the console through your browser; it is not a login.

## Settings

All optional.

| Variable | Image | Default | What it does |
|---|---|---|---|
| `POSTGRES_PASSWORD` | both | — | A password for the `postgres` role, set once when the data directory is first created. Needed to reach PostgreSQL from outside the container. |
| `POSTGRES_HOST_AUTH_METHOD` | both | `scram-sha-256` | How PostgreSQL treats connections from outside the container: `scram-sha-256` (password), `reject`, or `trust` (no password — anyone who can reach the port is the superuser). Any other value stops the container before the database is created. |
| `CONSOLE_MCP` | `pgrdf` | `on` | `off` starts with `/mcp` answering `503`; the console itself keeps working. |
| `CONSOLE_PUBLIC_URL` | `pgrdf` | `http://localhost:3303` | The address the console shows for `/mcp`. Set it when you map another port or use another host name. |
| `CONSOLE_ALLOWED_HOSTS` | `pgrdf` | — | Extra host names the console answers to, e.g. `myhost.lan`. |

## Versions

Images are versioned after pgRDF: `v0.6.44` carries pgRDF 0.6.44. When the same pgRDF is packaged again — a newer console, a PostgreSQL patch — the tag gets a suffix, `v0.6.44-2`, `v0.6.44-3`. A version tag never moves; `latest` names the newest release. Both images are always released together under the same version.

What a given image carries is on its labels (`docker inspect`): `tv.styk.pgrdf.version`, and on `pgrdf` also `tv.styk.pgrdf.console.version`.

## Verify what you pulled

Both images carry SLSA Build Provenance v1, signed by this repository's release workflow:

```bash
gh attestation verify oci://ghcr.io/styk-tv/pgrdf:v0.6.44 --repo styk-tv/pgrdf-pkg
gh attestation verify oci://ghcr.io/styk-tv/pgrdf-core:v0.6.44 --repo styk-tv/pgrdf-pkg
```

## How the images are made

Nothing upstream is compiled here. PostgreSQL comes from the official image (pinned by digest), pgRDF from its attested release bundle, and the console from its own attested image, added byte for byte as that image ships it. The only code built in this repository is two small Go programs: one starts PostgreSQL, the other runs PostgreSQL and the console side by side in `pgrdf`.

Every version and digest is written once, at the top of the [`Dockerfile`](./Dockerfile). The [release workflow](./.github/workflows/release.yml):

1. verifies pgRDF's and the console's attestations against their own repositories;
2. builds both images and tests them on amd64 and on arm64 ([`scripts/smoke-core.sh`](./scripts/smoke-core.sh), [`scripts/smoke-pgrdf.sh`](./scripts/smoke-pgrdf.sh));
3. publishes both by digest, compares each published architecture file by file with the image it tested, and checks that `pgrdf` is `pgrdf-core` plus layers;
4. attests both, and only then moves the version tag and `latest`;
5. pulls both with no credentials and tests them again.

To build and test on your own machine:

```bash
bash scripts/build-local.sh          # pgrdf-core:local and pgrdf:local
bash scripts/smoke-core.sh pgrdf-core:local
bash scripts/smoke-pgrdf.sh pgrdf:local
```
