#!/usr/bin/env python3
"""Profiles the compiler built ahead of time (`haxeon dev aot`, `out/aot/haxeon-aot`) with `perf`, by function.

The executable is built as a release ships it: optimized, without frame pointers and without a symbol table (its DWARF names
the functions). So the samples are recorded with DWARF call graphs, which unwind optimized frames, and their addresses are
named by `addr2line` from the DWARF, the generated C's `hx_<path>` functions. A profile of the bytecode on the VM's JIT
misjudges what the executable spends; this one is of the executable itself. The VM's own functions have no debug information:
they are named by the nearest exported function, so trust the compiler functions that call them, not their names.

  profile-aot.py record                  # the compiler compiling its own sources, as its build does
  profile-aot.py record -- ARGUMENTS     # any compile, with the compiler's arguments
  profile-aot.py self --top 30           # time in each function itself
  profile-aot.py inclusive --match Typer # time with the functions each calls
  profile-aot.py callers --match 'hl_hoexists|string_equal' --top 20   # which compiler functions reach a leaf

Only the thread with the most samples (the compile's) is reported.
"""
import argparse
import collections
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
EXECUTABLE = os.path.join(ROOT, "out", "aot", "haxeon-aot")
DATA = os.path.join(ROOT, "out", "aot", "profile.data")
SOURCE_ROOTS = ["src", "lib/portable", "stdlib"]
ENTRY = "compiler.driver.CompilerMain"
RUNTIME = "[runtime]"


def record(arguments, frequency):
    if not arguments:
        # The compiler's own sources in release mode, the arguments the perf guard builds them with.
        work = tempfile.mkdtemp(prefix="profile-aot-")
        listing = os.path.join(work, "sources.txt")
        with open(listing, "w") as out:
            for root in SOURCE_ROOTS:
                for directory, _, names in sorted(os.walk(os.path.join(ROOT, root))):
                    for name in sorted(names):
                        if name.endswith(".hx"):
                            out.write(os.path.relpath(os.path.join(directory, name), ROOT) + "\n")
        arguments = ["--build-mode=release", "--compat=haxe", f"--entry={ENTRY}"] + [f"--root={root}" for root in SOURCE_ROOTS] + [
            "--root=stdlib/compat", f"--sources-file={listing}", f"--output={os.path.join(work, 'compiler.hl')}"]
    # 32 KiB of stack per sample reaches the typer's deepest recursion; a lower rate keeps the data to a few hundred MB.
    command = ["perf", "record", "-F", str(frequency), "-e", "cycles:u", "--call-graph", "dwarf,32768", "-o", DATA, "--",
               EXECUTABLE] + arguments
    status = subprocess.run(command, cwd=ROOT).returncode
    if status != 0:
        sys.exit(f"profile-aot: the compile failed ({status})")


def samples():
    """The samples of the busiest thread, each its frames from the leaf, named."""
    script = subprocess.run(["perf", "script", "-i", DATA, "--show-mmap-events", "-F", "tid,ip"], capture_output=True,
                            text=True, check=True).stdout
    text = None
    stacks = []
    current = None
    for line in script.split("\n"):
        if "PERF_RECORD_MMAP" in line:
            if line.rstrip().endswith(EXECUTABLE) and "r-xp" in line:
                match = re.search(r"\[(0x[0-9a-f]+)\((0x[0-9a-f]+)\) @ (0x[0-9a-f]+)", line)
                text = tuple(int(group, 16) for group in match.groups())
            continue
        if not line.strip():
            continue
        if not line.startswith("\t"):
            current = []
            stacks.append((line.split()[0], current))
        elif current is not None:
            current.append(int(line.split()[0], 16))
    if text is None:
        sys.exit(f"profile-aot: {DATA} has no samples of {EXECUTABLE}")
    start, length, offset = text

    def address(ip):
        return ip - start + offset if start <= ip < start + length else None

    thread = collections.Counter(tid for tid, _ in stacks).most_common(1)[0][0]
    stacks = [frames for tid, frames in stacks if tid == thread]
    addresses = sorted({address(ip) for frames in stacks for ip in frames} - {None})
    lines = subprocess.run(["addr2line", "-f", "-e", EXECUTABLE], input="".join(f"{hex(a)}\n" for a in addresses),
                           capture_output=True, text=True, check=True).stdout.split("\n")
    names = {a: lines[2 * index] for index, a in enumerate(addresses)}
    return [[names.get(address(ip), RUNTIME) if address(ip) is not None else RUNTIME for ip in frames]
            for frames in stacks]


def report(mode, pattern, top):
    stacks = samples()
    total = len(stacks)
    counts = collections.Counter()
    for frames in stacks:
        if mode == "self":
            counts[next((frame for frame in frames if frame != RUNTIME), RUNTIME)] += 1
        elif mode == "inclusive":
            counts.update(set(frames))
        else:
            leaf = next((frame for frame in frames if frame != RUNTIME), RUNTIME)
            if re.search(pattern, leaf):
                counts[next((frame for frame in frames if frame.startswith("hx_")), RUNTIME)] += 1
    print(f"{total} samples of the compile's thread")
    if mode == "callers":
        print(f"{100 * sum(counts.values()) / total:5.1f}% in leaves matching {pattern}")
    shown = 0
    for name, count in counts.most_common():
        if mode != "callers" and not re.search(pattern, name):
            continue
        print(f"{100 * count / total:5.1f}% {name}")
        shown += 1
        if shown >= top:
            break


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=["record", "self", "inclusive", "callers"])
    parser.add_argument("--match", default=".", help="a regular expression: the functions shown, or the leaves for callers")
    parser.add_argument("--top", type=int, default=30)
    parser.add_argument("--frequency", type=int, default=499, help="samples per second when recording")
    parser.add_argument("arguments", nargs="*", help="after --, the compiler's arguments when recording")
    options = parser.parse_args()
    if options.mode == "record":
        record(options.arguments, options.frequency)
    else:
        report(options.mode, options.match, options.top)


if __name__ == "__main__":
    main()
