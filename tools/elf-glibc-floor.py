#!/usr/bin/env python3
"""Print the newest GLIBC_x.y symbol version the given files ask for.

    elf-glibc-floor.py FILE [FILE ...]      ->  GLIBC_2.39

That is the oldest glibc the files can run on: the "floor". It reads the bytes
and never runs the file, so a binary for another architecture is readable here,
and it needs nothing beyond python (no binutils).

    elf-glibc-floor.py --libc-release LIBC_SO  ->  the library's own release line,
                                                   e.g. "GNU C Library (Debian GLIBC 2.41-12) stable release version 2.41."

Prints an empty line when nothing matches; the caller decides what that means.
"""
from __future__ import annotations

import re
import sys

VERSION = re.compile(rb"GLIBC_([0-9]+(?:\.[0-9]+)+)")
RELEASE = re.compile(rb"GNU C Library \([^)]*\) [a-z ]*release version [0-9.]+")


def main() -> int:
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "--libc-release":
        m = RELEASE.search(open(args[1], "rb").read())
        print(m.group(0).decode() if m else "")
        return 0
    if not args or args[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    best: tuple[int, ...] | None = None
    for path in args:
        for m in VERSION.finditer(open(path, "rb").read()):
            v = tuple(int(x) for x in m.group(1).decode().split("."))
            if best is None or v > best:
                best = v
    print("GLIBC_" + ".".join(str(x) for x in best) if best else "")
    return 0


if __name__ == "__main__":
    sys.exit(main())
