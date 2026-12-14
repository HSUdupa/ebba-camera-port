#!/usr/bin/env python3
"""Rewrite one DT_NEEDED string inside an ELF's .dynstr, in place.

The stock OnePlusCamera's bundled libcamera_metadata.so declares
``DT_NEEDED libcutils.so`` even though it imports no libcutils symbol. The
dynamic linker then loads the system libcutils (which needs libbase/libc++),
which fails inside the app's linker namespace and aborts
``NativeLibraryKt.loadNativeLibraries()``. Retargeting the entry at ``libc.so``
(which libcamera_metadata really does use) keeps the bytes in .dynstr and
removes the bogus dependency.

The replacement is written as a NUL-padded string of the original length, so no
offsets or section sizes change.

Usage: patch_elf_needed.py <file.so> <old-soname> <new-soname>
"""
import sys
from pathlib import Path


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__, file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    old = sys.argv[2].encode() + b"\0"
    new = sys.argv[3].encode() + b"\0"
    if len(new) > len(old):
        print("error: replacement is longer than the original", file=sys.stderr)
        return 1

    data = path.read_bytes()
    count = data.count(old)
    if count == 0:
        print(f"error: {sys.argv[2]!r} not found in {path}", file=sys.stderr)
        return 1
    data = data.replace(old, new.ljust(len(old), b"\0"))
    path.write_bytes(data)
    print(f"  {path.name}: {sys.argv[2]} -> {sys.argv[3]} ({count} occurrence(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
