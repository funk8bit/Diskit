#!/usr/bin/env python3
"""Build a deterministic scan fixture: one wide folder, or an ordinary tree.

    make-scan-fixture.py wide DEST --files N
    make-scan-fixture.py tree DEST --fanout F --depth D --files-per-folder K

`wide` puts N files directly in DEST. `tree` puts K files in DEST and in every
folder below it, and F subfolders in each folder down to depth D. File i of a
folder is named `file-<i:07d>.dat` (file 0 is `file-0000000.dat`) and holds
i % 64 bytes; subfolder i is named `dir-<i:03d>` (`dir-000`).
The same arguments always make the same names, sizes and shape, on
any platform. DEST must not exist yet, so a fixture is never mixed with other
files. Prints the entry count it made.
"""

import argparse
import errno
import os
import sys

BINARY = getattr(os, "O_BINARY", 0)


def make_files(folder, count):
    for index in range(count):
        path = os.path.join(folder, f"file-{index:07d}.dat")
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | BINARY, 0o644)
        try:
            os.write(descriptor, b"x" * (index % 64))
        finally:
            os.close(descriptor)
    return count


def make_tree(folder, fanout, depth, files):
    made = make_files(folder, files)
    if depth == 0:
        return made
    for index in range(fanout):
        child = os.path.join(folder, f"dir-{index:03d}")
        os.mkdir(child)
        made += 1 + make_tree(child, fanout, depth - 1, files)
    return made


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("shape", choices=["wide", "tree"])
    parser.add_argument("dest")
    parser.add_argument("--files", type=int, help="files in the wide folder")
    parser.add_argument("--fanout", type=int, help="subfolders per tree folder")
    parser.add_argument("--depth", type=int, help="tree folder levels below DEST")
    parser.add_argument("--files-per-folder", type=int, help="files in every tree folder")
    arguments = parser.parse_args()
    if arguments.shape == "wide":
        if arguments.files is None or arguments.files < 0:
            parser.error("wide needs --files N, N >= 0")
    elif None in (arguments.fanout, arguments.depth, arguments.files_per_folder) or min(
        arguments.fanout, arguments.depth, arguments.files_per_folder
    ) < 0:
        parser.error("tree needs --fanout, --depth and --files-per-folder, each >= 0")
    try:
        os.makedirs(arguments.dest)
        if arguments.shape == "wide":
            made = make_files(arguments.dest, arguments.files)
        else:
            made = make_tree(arguments.dest, arguments.fanout, arguments.depth, arguments.files_per_folder)
    except OSError as error:
        advice = {
            errno.EEXIST: "remove it or choose a new DEST",
            errno.ENOSPC: "free space on that volume or choose another DEST",
            errno.EACCES: "choose a DEST you can write",
            errno.EMFILE: "raise the open-file limit",
        }.get(error.errno, "check the path and the volume")
        print(f"make-scan-fixture: {error.strerror}: {error.filename}; {advice}", file=sys.stderr)
        return 1
    print(f"{arguments.shape} {arguments.dest}: {made} entries below the root")
    return 0


if __name__ == "__main__":
    sys.exit(main())
