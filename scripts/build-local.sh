#!/usr/bin/env bash
# build-local.sh — build both images for this machine's architecture.
#
#   bash scripts/build-local.sh [tag]        default tag: local
#
# Produces pgrdf-core:<tag> and pgrdf:<tag> in the local docker. Nothing is
# pushed: published images come from the release workflow only.
#
# Then:
#   bash scripts/smoke-core.sh  pgrdf-core:<tag>
#   bash scripts/smoke-pgrdf.sh pgrdf:<tag>
#
# IMAGE_PREFIX  prepended to both image names (for a shared docker where plain
#               names might collide with someone else's), e.g. IMAGE_PREFIX=me-
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/pins.sh
source "$ROOT/scripts/lib/pins.sh"

TAG="${1:-local}"
PREFIX="${IMAGE_PREFIX:-}"
SHA="$(git -C "$ROOT" rev-parse --verify -q HEAD 2>/dev/null || true)"
[ -n "$SHA" ] || SHA=unknown

for target in core pgrdf; do
  case "$target" in
    core)  name="${PREFIX}pgrdf-core:${TAG}" ;;
    pgrdf) name="${PREFIX}pgrdf:${TAG}" ;;
  esac
  echo "── building $name (pgRDF $PIN_PGRDF_VERSION, console $PIN_CONSOLE_VERSION)"
  docker buildx build --load \
    --target "$target" \
    --build-arg "IMAGE_VERSION=${PIN_IMAGE_VERSION}" \
    --build-arg "GIT_SHA=${SHA}" \
    -t "$name" \
    -f "$ROOT/Dockerfile" "$ROOT"
done

bash "$ROOT/scripts/verify-layering.sh" local "${PREFIX}pgrdf-core:${TAG}" "${PREFIX}pgrdf:${TAG}"
