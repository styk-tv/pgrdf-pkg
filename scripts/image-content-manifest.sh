#!/usr/bin/env bash
# image-content-manifest.sh — print WHAT AN IMAGE CONTAINS, in a form two
# machines can compare with `diff`.
#
#   bash scripts/image-content-manifest.sh <image ref> [--rootfs DIR]
#
# One line per thing in the image's file system (type, mode, owner, sha256 of
# the content or the link target, path), sorted by path, after one line per
# setting a container started from it would get (entrypoint, environment,
# ports, volumes, user, health check, labels).
#
# What it is for: a release gate builds and smokes an image, and a later step
# builds the image again to publish it. Those are two builds. This manifest is
# how the workflow shows that the published image is the smoked one — every
# file and every setting — instead of assuming it. Layer digests and build
# timestamps are deliberately not part of it: they differ between two builds
# of identical content and say nothing about what runs.
#
# The image is never started (docker create + docker export), so an image for
# another architecture can be read on this host.
#
# --rootfs DIR  also leave the exported file system in DIR (must not exist).
set -euo pipefail

REF="${1:?usage: image-content-manifest.sh <image ref> [--rootfs DIR]}"
ROOTFS=""
if [ "${2:-}" = "--rootfs" ]; then
  ROOTFS="${3:?--rootfs needs a directory}"
  [ ! -e "$ROOTFS" ] || { echo "refusing to write into an existing path: $ROOTFS" >&2; exit 1; }
fi

cid="$(docker create "$REF")"
trap 'docker rm -f "$cid" >/dev/null 2>&1 || true' EXIT

# The settings. Named one by one: `docker image inspect` prints a few more
# fields than these, and which ones depends on the docker version reading it.
docker image inspect "$REF" --format '{{json .Config}}' | python3 -c '
import json, sys
c = json.load(sys.stdin)
for key in ("Entrypoint", "Cmd", "User", "WorkingDir", "StopSignal", "ExposedPorts", "Volumes", "Healthcheck"):
    print("config %s %s" % (key, json.dumps(c.get(key) or None, sort_keys=True)))
for e in sorted(c.get("Env") or []):
    print("config Env %s" % e)
for k, v in sorted((c.get("Labels") or {}).items()):
    print("config Label %s=%s" % (k, v))
'

# The file system. docker adds a few empty mount points and placeholders to
# every container it creates; they are not part of the image, so the tool
# leaves them out (the same list on both sides of any comparison).
TOOL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tools/tar-content-manifest.py"
if [ -n "$ROOTFS" ]; then
  docker export "$cid" | python3 "$TOOL" --rootfs "$ROOTFS"
else
  docker export "$cid" | python3 "$TOOL"
fi
