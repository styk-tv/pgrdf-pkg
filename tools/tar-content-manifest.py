#!/usr/bin/env python3
"""Read a tar stream on stdin (a `docker export`) and print one line per entry:

    <type> <mode> <uid>:<gid> <sha256 of content | link target | -> <path>

sorted by path. Used by scripts/image-content-manifest.sh to compare two
images by what they contain rather than by their layer digests.

    tar-content-manifest.py [--rootfs DIR]

--rootfs DIR also writes the regular files, directories and symlinks to DIR, so
a later step can read them (for example to compare a library across two
architectures). Ownership is not reproduced there; the printed manifest is
where ownership is recorded.

Entries docker itself adds to every created container are skipped: they are
mount points and placeholders, not part of the image.
"""
from __future__ import annotations

import hashlib
import os
import sys
import tarfile

# Exactly what `docker create` adds to an image's file system.
DOCKER_ADDED = {
    ".dockerenv",
    "dev", "dev/console", "dev/pts", "dev/shm",
    "proc", "sys",
    "etc/hostname", "etc/hosts", "etc/mtab", "etc/resolv.conf",
}

KIND = {
    tarfile.REGTYPE: "file", tarfile.AREGTYPE: "file", tarfile.DIRTYPE: "dir",
    tarfile.SYMTYPE: "symlink", tarfile.LNKTYPE: "hardlink",
    tarfile.CHRTYPE: "chardev", tarfile.BLKTYPE: "blockdev", tarfile.FIFOTYPE: "fifo",
}


def main() -> int:
    rootfs = None
    if len(sys.argv) == 3 and sys.argv[1] == "--rootfs":
        rootfs = os.path.abspath(sys.argv[2])
        os.makedirs(rootfs, exist_ok=True)
    elif len(sys.argv) != 1:
        print(__doc__, file=sys.stderr)
        return 2

    def target(path: str) -> str | None:
        """Where `path` goes under --rootfs, or None when nothing is written."""
        if rootfs is None or path.startswith("/") or ".." in path.split("/"):
            return None
        return os.path.join(rootfs, path)

    rows = []
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|*") as tar:
        for m in tar:
            path = m.name
            while path.startswith("./"):
                path = path[2:]
            path = path.strip("/")
            if not path or path in DOCKER_ADDED:
                continue
            kind = KIND.get(m.type, "other")
            out = target(path)
            if kind == "file":
                h = hashlib.sha256()
                f = tar.extractfile(m)
                w = None
                if out is not None:
                    os.makedirs(os.path.dirname(out), exist_ok=True)
                    w = open(out, "wb")
                while True:
                    chunk = f.read(1 << 20)
                    if not chunk:
                        break
                    h.update(chunk)
                    if w is not None:
                        w.write(chunk)
                if w is not None:
                    w.close()
                    os.chmod(out, (m.mode & 0o777) | 0o600)
                what = h.hexdigest()
            elif kind in ("symlink", "hardlink"):
                what = "-> " + m.linkname
                if out is not None and kind == "symlink":
                    os.makedirs(os.path.dirname(out), exist_ok=True)
                    if not os.path.lexists(out):
                        os.symlink(m.linkname, out)
            else:
                what = "-"
                if out is not None and kind == "dir":
                    os.makedirs(out, exist_ok=True)
            rows.append((path, "%s %04o %d:%d %s %s" % (kind, m.mode & 0o7777, m.uid, m.gid, what, path)))
    for _, line in sorted(rows):
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
