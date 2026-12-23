#!/usr/bin/env bash
# check-readme.sh — the README names the release the Dockerfile's pins build.
#
#   bash scripts/check-readme.sh
#
# The README tells a person which version to pull and what it carries. Those
# are the same facts as the pins, written a second time, so they are compared
# here instead of trusted: a pin that moves without the README stops CI.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/pins.sh
source "$ROOT/scripts/lib/pins.sh"

rc=0
need() { # <fixed string the README must contain> <what it is>
  if ! grep -qF -- "$1" "$ROOT/README.md"; then
    echo "✗ README.md does not say '$1' ($2)" >&2
    rc=1
  fi
}

need "**Current release: \`${PIN_IMAGE_VERSION}\`** — pgRDF ${PIN_PGRDF_VERSION} · PostgreSQL ${PIN_POSTGRES_SERVER_VERSION} · console ${PIN_CONSOLE_VERSION}." "the current-release line"
need "oci://ghcr.io/styk-tv/pgrdf:${PIN_IMAGE_VERSION} " "the verification command for pgrdf"
need "oci://ghcr.io/styk-tv/pgrdf-core:${PIN_IMAGE_VERSION} " "the verification command for pgrdf-core"

[ "$rc" = 0 ] || { echo "The README and the Dockerfile's pins disagree. Update the README in the commit that moves the pin." >&2; exit 1; }
echo "✓ README.md names ${PIN_IMAGE_VERSION} (pgRDF ${PIN_PGRDF_VERSION}, PostgreSQL ${PIN_POSTGRES_SERVER_VERSION}, console ${PIN_CONSOLE_VERSION})"
