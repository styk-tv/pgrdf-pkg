#!/usr/bin/env bash
# pins.sh — the versions and digests this repo consumes.
#
# They are written ONCE, as the `ARG NAME=value` lines at the top of the
# Dockerfile. This file reads those lines; no script keeps a copy. Source it:
#
#   source scripts/lib/pins.sh
#
# and use the PIN_* variables. A missing or malformed pin stops the caller
# here, by name, rather than somewhere later with an empty string.

_pins_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

_pin() {
  local v
  v="$(sed -n "s/^ARG $1=//p" "$_pins_root/Dockerfile" | head -1)"
  if [ -z "$v" ]; then
    echo "pins: the Dockerfile has no 'ARG $1=<value>' line" >&2
    return 1
  fi
  printf '%s' "$v"
}

_pin_must_match() { # name, value, extended regex
  if ! printf '%s' "$2" | grep -Eq "$3"; then
    echo "pins: $1 is '$2', which is not of the form $3" >&2
    return 1
  fi
}

PIN_PGRDF_VERSION="$(_pin PGRDF_VERSION)" || exit 1
PIN_PKG_REVISION="$(_pin PKG_REVISION)" || exit 1
PIN_CONSOLE_VERSION="$(_pin CONSOLE_VERSION)" || exit 1
PIN_CONSOLE_IMAGE="$(_pin CONSOLE_IMAGE)" || exit 1
PIN_POSTGRES_IMAGE="$(_pin POSTGRES_IMAGE)" || exit 1
_pin_bundle="$(_pin PGRDF_BUNDLE_AMD64)" || exit 1

_pin_must_match PGRDF_VERSION "$PIN_PGRDF_VERSION" '^[0-9]+\.[0-9]+\.[0-9]+$' || exit 1
_pin_must_match PKG_REVISION "$PIN_PKG_REVISION" '^[1-9][0-9]*$' || exit 1
_pin_must_match CONSOLE_VERSION "$PIN_CONSOLE_VERSION" '^[0-9]+\.[0-9]+\.[0-9]+$' || exit 1

# The console image is written with ${CONSOLE_VERSION} in it; resolve that.
# shellcheck disable=SC2016
PIN_CONSOLE_IMAGE="$(printf '%s' "$PIN_CONSOLE_IMAGE" | sed "s/\${CONSOLE_VERSION}/$PIN_CONSOLE_VERSION/")"
_pin_must_match CONSOLE_IMAGE "$PIN_CONSOLE_IMAGE" "^ghcr\.io/[a-z0-9._/-]+:${PIN_CONSOLE_VERSION//./\\.}@sha256:[0-9a-f]{64}\$" || exit 1
PIN_CONSOLE_REPO="${PIN_CONSOLE_IMAGE%%:*}"
PIN_CONSOLE_DIGEST="${PIN_CONSOLE_IMAGE##*@}"

# pgRDF's bundle: one artifact per architecture, tagged <version>-pg18-<arch>.
PIN_PGRDF_BUNDLE_REPO="${_pin_bundle%%:*}"
_pin_must_match PGRDF_BUNDLE_AMD64 "$PIN_PGRDF_BUNDLE_REPO" '^ghcr\.io/[a-z0-9._/-]+$' || exit 1

# postgres:<minor>-<suite>@sha256:...  → the server version the image must run.
_pin_must_match POSTGRES_IMAGE "$PIN_POSTGRES_IMAGE" '^postgres:[0-9]+\.[0-9]+-[a-z]+@sha256:[0-9a-f]{64}$' || exit 1
PIN_POSTGRES_SERVER_VERSION="${PIN_POSTGRES_IMAGE#postgres:}"
PIN_POSTGRES_SERVER_VERSION="${PIN_POSTGRES_SERVER_VERSION%%-*}"

# The version both images are released under: v<pgRDF version>, with
# -<revision> appended from the second packaging of one pgRDF version on.
if [ "$PIN_PKG_REVISION" = "1" ]; then
  PIN_IMAGE_VERSION="v${PIN_PGRDF_VERSION}"
else
  PIN_IMAGE_VERSION="v${PIN_PGRDF_VERSION}-${PIN_PKG_REVISION}"
fi

export PIN_PGRDF_VERSION PIN_PKG_REVISION PIN_CONSOLE_VERSION PIN_CONSOLE_IMAGE PIN_CONSOLE_REPO PIN_CONSOLE_DIGEST
export PIN_PGRDF_BUNDLE_REPO PIN_POSTGRES_IMAGE PIN_POSTGRES_SERVER_VERSION PIN_IMAGE_VERSION

# Run directly, it prints them.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  env | grep '^PIN_' | sort
fi
