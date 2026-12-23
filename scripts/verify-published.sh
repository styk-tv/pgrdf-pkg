#!/usr/bin/env bash
# verify-published.sh — the published image IS the gated image.
#
#   bash scripts/verify-published.sh <name> <image repo> <index digest> <dir with gated-<name>-<arch>.txt>
#
# <name> is core or pgrdf: which of the two images this is.
#
# The release workflow smokes an image built for each architecture, then builds
# both again to publish them. This script closes the gap between those two
# builds: for each architecture in the published index it reads the published
# image (scripts/image-content-manifest.sh) and compares it, file by file and
# setting by setting, with the manifest recorded from the image that was
# smoked. A difference means what would be pulled is not what was tested, and
# the workflow stops before any tag moves and before anything is attested.
#
# It also refuses an index that holds anything other than one image per
# expected architecture: an extra entry is something no gate looked at.
#
# ARCHES          the architectures expected (default: "amd64 arm64")
# GIT_SHA         when set, each published image's revision label must equal it
set -euo pipefail

NAME="${1:?usage: verify-published.sh <name> <image repo> <index digest> <gated dir>}"
IMAGE="${2:?image repo required}"
INDEX="${3:?index digest required}"
GATED="${4:?directory holding gated-<name>-<arch>.txt required}"
ARCHES="${ARCHES:-amd64 arm64}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() { echo "✗ $1" >&2; exit 1; }
ok()   { echo "  ✓ $1"; }

[[ "$INDEX" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "not a sha256 digest: '$INDEX'"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

docker buildx imagetools inspect "${IMAGE}@${INDEX}" --raw > "$work/index.json"

# The index: exactly one linux image per expected architecture, nothing else.
python3 -c '
import json, sys
index = json.load(open(sys.argv[1]))
want = sorted(sys.argv[2].split())
if "manifests" not in index:
    sys.exit("%s is a single image, not a multi-architecture index" % sys.argv[3])
got = []
for m in index["manifests"]:
    p = m.get("platform") or {}
    if p.get("os") != "linux" or p.get("architecture") not in want or p.get("variant") not in (None, "v8"):
        sys.exit("the published index holds an entry no gate examined: %s %s" % (m.get("digest"), p))
    got.append(p["architecture"])
if sorted(got) != want:
    sys.exit("the published index holds architectures %s, expected exactly %s" % (sorted(got), want))
' "$work/index.json" "$ARCHES" "${IMAGE}@${INDEX}" || fail "the published index is not what this workflow builds"
ok "index ${INDEX} holds exactly: ${ARCHES}"

for arch in $ARCHES; do
  [ -s "$GATED/gated-${NAME}-${arch}.txt" ] || fail "no gated manifest for ${arch} at $GATED/gated-${NAME}-${arch}.txt"
  adig="$(python3 -c '
import json, sys
index = json.load(open(sys.argv[1]))
print(next(m["digest"] for m in index["manifests"] if (m.get("platform") or {}).get("architecture") == sys.argv[2]))
' "$work/index.json" "$arch")"
  bash "$ROOT/scripts/image-content-manifest.sh" "${IMAGE}@${adig}" > "$work/published-${arch}.txt"
  if ! diff -u "$GATED/gated-${NAME}-${arch}.txt" "$work/published-${arch}.txt" > "$work/diff-${arch}.txt"; then
    echo "── gated (-) against published (+), linux/${arch}:" >&2
    head -80 "$work/diff-${arch}.txt" >&2
    fail "linux/${arch} ${adig}: the published image differs from the image that was smoked"
  fi
  if [ -n "${GIT_SHA:-}" ]; then
    grep -qx "config Label org.opencontainers.image.revision=${GIT_SHA}" "$work/published-${arch}.txt" \
      || fail "linux/${arch} ${adig}: revision label is not the building commit ${GIT_SHA}"
  fi
  ok "linux/${arch} ${adig}: identical to the smoked image ($(wc -l < "$work/published-${arch}.txt" | tr -d ' ') entries compared)"
done

echo "✓ published ${IMAGE}@${INDEX} is, file by file and setting by setting, what was smoked"
