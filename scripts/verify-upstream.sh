#!/usr/bin/env bash
# verify-upstream.sh — consult every upstream pin BEFORE anything is built
# from it.
#
#   bash scripts/verify-upstream.sh
#
# This repo compiles neither pgRDF nor the console; it adds each as a layer
# from an artifact another repository published. So the question this script
# answers is not "does it build" but "are these the artifacts their own
# repositories attest to, and are the two architectures one release":
#
#   pgRDF     gh attestation verify, both architectures, at the pinned version
#   console   the pinned tag still names the pinned index digest;
#             gh attestation verify on the index and on each architecture;
#             both architectures carry the same full source revision and the
#             pinned version; the two binaries need the same glibc (a different
#             floor per architecture means they were built on different bases)
#
# Every exit code here is the gate; nothing is piped through a filter that
# could report its own status instead.
#
# Needs: gh (authenticated), docker with buildx, python3. All reads are of
# public packages, so no registry login is required.
# In GitHub Actions the verified per-architecture refs, each BY DIGEST, are
# written to $GITHUB_OUTPUT: pgrdf_amd64 / pgrdf_arm64 (what the build pulls)
# and console_amd64 / console_arm64 (what the smoke compares the binary with).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/pins.sh
source "$ROOT/scripts/lib/pins.sh"

PGRDF="$PIN_PGRDF_VERSION"
PGRDF_REPO="styk-tv/pgRDF"
PGRDF_BUNDLE="$PIN_PGRDF_BUNDLE_REPO"
CONSOLE_IMAGE="$PIN_CONSOLE_REPO"
CONSOLE_REPO="styk-tv/pgrdf-web-console"
CONSOLE_VERSION="$PIN_CONSOLE_VERSION"
CONSOLE_DIGEST="$PIN_CONSOLE_DIGEST"

fail() { echo "✗ $1" >&2; exit 1; }
ok()   { echo "  ✓ $1"; }

echo "── pgRDF ${PGRDF} (${PGRDF_REPO})"
for arch in amd64 arm64; do
  # Resolve the tag ONCE, verify that digest, and hand that digest to the
  # build: the attestation is then of exactly what gets built from.
  pdig="$(docker buildx imagetools inspect "${PGRDF_BUNDLE}:${PGRDF}-pg18-${arch}" --format '{{.Manifest.Digest}}')"
  [[ "$pdig" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "could not resolve pgrdf-bundle:${PGRDF}-pg18-${arch} to a digest (got '${pdig}')"
  gh attestation verify "oci://${PGRDF_BUNDLE}@${pdig}" -R "$PGRDF_REPO" >/dev/null
  ok "pgrdf-bundle:${PGRDF}-pg18-${arch} = ${pdig}, attested by ${PGRDF_REPO}"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "pgrdf_${arch}=${PGRDF_BUNDLE}@${pdig}" >> "$GITHUB_OUTPUT"; fi
done

echo "── console ${CONSOLE_VERSION} (${CONSOLE_REPO})"
tag_digest="$(docker buildx imagetools inspect "${CONSOLE_IMAGE}:${CONSOLE_VERSION}" --format '{{.Manifest.Digest}}')"
[ "$tag_digest" = "$CONSOLE_DIGEST" ] || fail "${CONSOLE_IMAGE}:${CONSOLE_VERSION} now names ${tag_digest}, the Dockerfile pins ${CONSOLE_DIGEST} — the tag moved, or the pin is of another release"
ok "tag ${CONSOLE_VERSION} names the pinned index digest"

gh attestation verify "oci://${CONSOLE_IMAGE}@${CONSOLE_DIGEST}" -R "$CONSOLE_REPO" >/dev/null
ok "index ${CONSOLE_DIGEST} is attested by ${CONSOLE_REPO}"

work="$(mktemp -d)"
cids=""
cleanup() {
  local c
  for c in $cids; do docker rm -f "$c" >/dev/null 2>&1 || true; done
  rm -rf "$work"
}
trap cleanup EXIT

docker buildx imagetools inspect "${CONSOLE_IMAGE}@${CONSOLE_DIGEST}" --raw > "$work/index.json"

rev_ref=""
floor_ref=""
for arch in amd64 arm64; do
  adig="$(python3 -c '
import json, sys
index = json.load(open(sys.argv[1]))
found = [m["digest"] for m in index.get("manifests", [])
         if (m.get("platform") or {}).get("os") == "linux" and (m.get("platform") or {}).get("architecture") == sys.argv[2]]
if len(found) != 1:
    sys.exit("the console index holds %d linux/%s manifests, expected exactly 1" % (len(found), sys.argv[2]))
print(found[0])
' "$work/index.json" "$arch")"
  ref="${CONSOLE_IMAGE}@${adig}"

  gh attestation verify "oci://${ref}" -R "$CONSOLE_REPO" >/dev/null
  ok "linux/${arch} ${adig} is attested by ${CONSOLE_REPO}"

  docker buildx imagetools inspect "$ref" --format '{{json .Image}}' > "$work/image-${arch}.json"
  labels="$(python3 -c '
import json, sys
image = json.load(open(sys.argv[1]))
labels = (image.get("config") or {}).get("Labels") or {}
print(labels.get("org.opencontainers.image.revision", ""))
print(labels.get("org.opencontainers.image.version", ""))
' "$work/image-${arch}.json")"
  rev="$(printf '%s\n' "$labels" | sed -n 1p)"
  ver="$(printf '%s\n' "$labels" | sed -n 2p)"
  [[ "$rev" =~ ^[0-9a-f]{40}$ ]] || fail "linux/${arch}: org.opencontainers.image.revision is not a full commit id: '${rev}'"
  [ "$ver" = "$CONSOLE_VERSION" ] || fail "linux/${arch}: org.opencontainers.image.version is '${ver}', the pin is ${CONSOLE_VERSION}"

  # The binary itself: read, never run, so the other architecture is readable here.
  cid="$(docker create "$ref")"; cids="$cids $cid"
  docker cp "$cid:/pgrdf-console" "$work/pgrdf-console-${arch}" >/dev/null
  floor="$(python3 "$ROOT/tools/elf-glibc-floor.py" "$work/pgrdf-console-${arch}")"
  [ -n "$floor" ] || fail "linux/${arch}: no GLIBC_ version found in /pgrdf-console — is it still the dynamically linked binary this repo expects?"
  ok "linux/${arch}: revision ${rev}, version ${ver}, needs ${floor}"

  if [ -z "$rev_ref" ]; then
    rev_ref="$rev"; floor_ref="$floor"
  else
    [ "$rev" = "$rev_ref" ] || fail "the two architectures were built from different commits: ${rev_ref} and ${rev}"
    [ "$floor" = "$floor_ref" ] || fail "the two architectures need different glibc versions (${floor_ref} and ${floor}): they were built on different bases"
  fi
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "console_${arch}=${ref}" >> "$GITHUB_OUTPUT"; fi
done

echo "✓ upstream pins verified — pgRDF ${PGRDF}; console ${CONSOLE_VERSION} at ${CONSOLE_DIGEST}, one commit (${rev_ref}), one glibc floor (${floor_ref})"
