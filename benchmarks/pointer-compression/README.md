# Compressed references in object fields

This standalone Linux x86-64 experiment measures the space and speed tradeoff of storing
managed links as 32-bit offsets. It leaves HashLink and the compiler unchanged. It uses
the field shapes of the two cross-language trees, with its own arena and tracing loop.
The [feasibility report](../../docs/reports/2026-12-pointer-compression.md) describes the
measurements and required changes to the runtime.

## Run

Use Python 3, a C11 compiler, GNU time and taskset. The default CPU is the first allowed
by the process affinity mask. Use a multiple of three runs to balance position in each round.

```sh
python3 benchmarks/pointer-compression/run.py --depth 19 --runs 9
python3 benchmarks/pointer-compression/run.py --cc clang --sanitize --depth 12 --runs 1 --json out/pointer-check.json
```

The runner compiles six binaries without link-time optimization, discards one warmup
per binary, and rotates the layouts in separate processes pinned to the same CPU.
The table reports median phase times in milliseconds and maximum process RSS in MiB.
The default artifact `out/pointer-compression.json` includes the machine, compiler,
load and individual timings in nanoseconds. Sanitized runs are for correctness only.

| Layout | Stored link | Virtual address reservation |
|---|---|---|
| native | Full pointer | Rounded arena size plus one guard page |
| offset | Unsigned byte offset from the arena base | 4 GiB |
| scaled | Unsigned offset in units of eight bytes | 32 GiB |

Each process reserves one mapping and makes only the pages that hold the tree writable.
Offset zero represents null. The first page stays inaccessible. Roots, type pointers,
the trace stack and the native call interface keep their full width. Reservation can
fail under address space limits. A depth of 19 builds 1,048,575 nodes. Each extra level
roughly doubles memory and work. The runner caps depth at 24, where the largest tree
alone occupies about 1.25 GiB.

## What each phase measures

- **Build** reconstructs the tree in preorder on previously touched pages. It includes
  initialization and child stores. There are no refills, collection pauses or write barriers.
- **Visit** counts the binary tree, or computes and checks Merkle hashes before counting.
- **Trace** clears a bitmap and marks reachable objects from one root using two known
  field slots. A real collector also has to find roots, determine layouts and manage pages.
- **Native call** passes one decoded child per record through a separately compiled
  identity function, validates the returned pointer and stores it back. All three layouts
  perform the same membership and object-boundary checks. The callee treats nodes as opaque.
- **Chase** follows a deterministic shuffled cycle once, starting after a correctness
  trace. The second link aliases the first. The cycle includes every record.

The probe checks sizes at compile time. Each process checks null, first and last nodes,
the upper range of compressed offsets, invalid external stores, cycles, aliases,
disconnected subtrees, counts and the native round trip. A failed check exits nonzero.
There is no aggregate time because the phases represent different access patterns.
