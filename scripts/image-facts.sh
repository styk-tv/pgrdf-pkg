#!/usr/bin/env bash
# image-facts.sh — the facts about one architecture's image that must be THE
# SAME on every architecture of a release.
#
#   bash scripts/image-facts.sh <rootfs dir>
#
# <rootfs dir> is the image's file system as written by
# `scripts/image-content-manifest.sh <image> --rootfs <dir>`.
#
# Prints lines with nothing architecture-specific in them, so the release
# workflow compares the two architectures with a plain `diff`:
#
#   libc                   the C library the image ships (its own release line)
#   extension_glibc_floor  the newest glibc any PostgreSQL extension library needs
#   console_glibc_floor    the newest glibc the console binary needs
#                          (only when the image carries the console)
#
# Why these: an upstream can build its two architectures on different bases
# with the source revision identical on both. A revision label cannot show
# that; the bytes can.
set -euo pipefail

ROOTFS="${1:?usage: image-facts.sh <rootfs dir>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/tools/elf-glibc-floor.py"

libc_files=("$ROOTFS"/lib/*-linux-gnu/libc.so.6)
[ -f "${libc_files[0]}" ] || { echo "no libc.so.6 under $ROOTFS/lib/<arch>-linux-gnu/" >&2; exit 1; }
[ "${#libc_files[@]}" = 1 ] || { echo "more than one libc.so.6 under $ROOTFS/lib/" >&2; exit 1; }

libc="$(python3 "$TOOL" --libc-release "${libc_files[0]}")"
ext="$(python3 "$TOOL" "$ROOTFS"/usr/lib/postgresql/18/lib/*.so)"
if [ -z "$libc" ] || [ -z "$ext" ]; then
  echo "could not read the facts (libc='$libc' extension='$ext')" >&2
  exit 1
fi

echo "libc=$libc"
echo "extension_glibc_floor=$ext"
if [ -e "$ROOTFS/usr/local/bin/pgrdf-console" ]; then
  console="$(python3 "$TOOL" "$ROOTFS/usr/local/bin/pgrdf-console")"
  [ -n "$console" ] || { echo "could not read the console's glibc floor" >&2; exit 1; }
  echo "console_glibc_floor=$console"
fi
