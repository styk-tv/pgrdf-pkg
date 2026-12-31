#!/usr/bin/env bash
# verify-layering.sh — the two images share their first layer.
#
#   bash scripts/verify-layering.sh local    <pgrdf-core image>      <pgrdf image>
#   bash scripts/verify-layering.sh registry <pgrdf-core repo@index> <pgrdf repo@index>
#
# The README says both images start with the same layer, PostgreSQL with
# pgRDF: whoever has pulled one has most of the other, and a third image can
# be composed on that layer alone. This script is where that sentence is
# checked instead of assumed.
#
#   pgrdf-core   layer 1  PostgreSQL and pgRDF (files)
#                layer 2  its database
#   pgrdf        layer 1  the same layer, by digest
#                layer 2  its own database (the console's role and settings)
#                then     the console
#
#   local     compares the two images in this docker (uncompressed layer ids)
#   registry  compares the two published indexes, architecture by architecture
#             (the layer digests a pull actually fetches)
#
# ARCHES   registry mode: the architectures to compare (default: "amd64 arm64")
set -euo pipefail

MODE="${1:?usage: verify-layering.sh local|registry <pgrdf-core> <pgrdf>}"
CORE="${2:?pgrdf-core image required}"
FULL="${3:?pgrdf image required}"
ARCHES="${ARCHES:-amd64 arm64}"

fail() { echo "✗ $1" >&2; exit 1; }
ok()   { echo "  ✓ $1"; }

# compare <label> <file: core layers, one per line> <file: pgrdf layers>
compare() {
  python3 -c '
import sys
label = sys.argv[1]
core = [l.strip() for l in open(sys.argv[2]) if l.strip()]
full = [l.strip() for l in open(sys.argv[3]) if l.strip()]
if len(core) != 2:
    sys.exit("%s: pgrdf-core has %d layers, expected 2 (PostgreSQL with pgRDF, and the database)" % (label, len(core)))
if len(full) < 3:
    sys.exit("%s: pgrdf has %d layers: the console is missing" % (label, len(full)))
if full[0] != core[0]:
    sys.exit("%s: the first layers differ\n  pgrdf-core  %s\n  pgrdf       %s" % (label, core[0], full[0]))
if full[1] == core[1]:
    sys.exit("%s: pgrdf carries pgrdf-core\x27s database layer; its own must hold the console\x27s role" % label)
print("  ✓ %s: both images start with layer %s; pgrdf-core adds 1, pgrdf adds %d" % (label, core[0][:19], len(full) - 1))
' "$1" "$2" "$3" || fail "the two images do not share their first layer"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

case "$MODE" in
  local)
    docker image inspect "$CORE" --format '{{range .RootFS.Layers}}{{println .}}{{end}}' > "$work/core.txt"
    docker image inspect "$FULL" --format '{{range .RootFS.Layers}}{{println .}}{{end}}' > "$work/full.txt"
    compare "local" "$work/core.txt" "$work/full.txt"
    ;;
  registry)
    layers_of() { # <repo@index digest> <arch> → layer digests, one per line
      local ref="$1" arch="$2" repo adig
      repo="${ref%@*}"
      docker buildx imagetools inspect "$ref" --raw > "$work/index.json"
      adig="$(python3 -c '
import json, sys
index = json.load(open(sys.argv[1]))
found = [m["digest"] for m in index.get("manifests", []) if (m.get("platform") or {}).get("os") == "linux" and (m.get("platform") or {}).get("architecture") == sys.argv[2]]
if len(found) != 1:
    sys.exit("expected one linux/%s image in %s, found %d" % (sys.argv[2], sys.argv[3], len(found)))
print(found[0])
' "$work/index.json" "$arch" "$ref")"
      docker buildx imagetools inspect "${repo}@${adig}" --raw | python3 -c '
import json, sys
for layer in json.load(sys.stdin)["layers"]:
    print(layer["digest"])
'
    }
    for arch in $ARCHES; do
      layers_of "$CORE" "$arch" > "$work/core-$arch.txt"
      layers_of "$FULL" "$arch" > "$work/full-$arch.txt"
      compare "linux/$arch" "$work/core-$arch.txt" "$work/full-$arch.txt"
    done
    ;;
  *)
    fail "unknown mode '$MODE' (local or registry)"
    ;;
esac

ok "pgrdf-core and pgrdf share the PostgreSQL + pgRDF layer"
