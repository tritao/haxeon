# Compressed managed links on 64-bit Linux

**Decision.** Keep the shipping VM layout unchanged. The [standalone C probe](../../benchmarks/pointer-compression/README.md)
supports trying eight-byte scaled offsets in an isolated runtime experiment. They give the same
field density as byte offsets with eight times the address range. Requiring a contiguous 32 GiB
virtual reservation and eight-byte alignment for every eligible target is a real constraint.

## How much space is available?

Only the two child links change. The type pointer, full nullable integer values, presence flags
and ordinary native pointers keep their existing representations. The sizes below come from C
compile-time assertions. The RSS figures cover a whole probe process holding 2,097,151 nodes.

| Shape | Native bytes | Compressed bytes | Reduction | Native peak MiB | Compressed peak MiB |
|---|---:|---:|---:|---:|---:|
| Binary | 24 | 16 | 33.3% | 49.66 | 33.66 |
| Merkle | 40 | 32 | 20.0% | 81.66 | 65.66 |

Both compressed forms saved 16 MiB at depth 20 and 8 MiB at depth 19. These are dense arena
measurements. HashLink process RSS also depends on page reuse, collection pacing, and the rest of
the heap. One compressed link alone may just create four bytes of end padding.

## Time and locality

Linux x86-64, Intel Core Ultra 9 285H, GCC 13.3 at `-O2`. Nine rotating samples per layout after
one warmup, CPU 3, depth 20. Each column gives a separate median in milliseconds. Visit includes
hashing for the Merkle shape. The trace is an explicit single-threaded bitmap walk. The native
call column measures one checked round trip per node through an opaque C function.

| Shape | Layout | Build | Visit | Trace | Native call | Shuffled cycle |
|---|---|---:|---:|---:|---:|---:|
| Binary | Native | 12.05 | 6.29 | 11.61 | 7.24 | 729.21 |
| Binary | Byte offsets | 9.77 | 5.10 | 10.28 | 6.81 | 705.85 |
| Binary | Scaled offsets | 9.60 | 6.11 | 9.91 | 6.88 | 690.95 |
| Merkle | Native | 16.01 | 24.37 | 12.14 | 9.39 | 761.32 |
| Merkle | Byte offsets | 13.29 | 20.36 | 12.51 | 8.48 | 749.69 |
| Merkle | Scaled offsets | 13.82 | 21.45 | 13.19 | 8.63 | 765.68 |

Both shapes built faster with compressed links. The Merkle trace took longer with both encodings.
At depth 19 the binary native-call loop also rose from 3.77 ms to 4.10 ms with scaled offsets.
At depth 15 (65,535 nodes, 15 rounds on CPU 5), the Merkle native-call loop rose from 0.204 to
0.241 ms. The host was shared. During the depth 20 job load went from 9.1 to 12.2 on 16 logical
CPUs and median absolute deviations ranged from 0.7% to 13.5% of the phase median. Some runs
overlapped separate counter measurements on CPU 5. Small timing differences are uncertain.

Six additional rotating rounds on CPU 5 at depth 19 counted user-mode events for the entire probe,
including untimed setup, validation and the shuffled cycle. Each cell gives the median in millions.

| Shape | Layout | Instructions | L1 data load misses | Last-level cache load misses |
|---|---|---:|---:|---:|
| Binary | Native | 225.17 | 5.14 | 2.39 |
| Binary | Byte offsets | 250.50 | 4.29 | 1.97 |
| Binary | Scaled offsets | 257.60 | 4.34 | 1.99 |
| Merkle | Native | 257.64 | 6.75 | 2.87 |
| Merkle | Byte offsets | 300.59 | 5.57 | 2.43 |
| Merkle | Scaled offsets | 299.02 | 5.62 | 2.43 |

The compressed representations traded extra instructions for fewer cache misses. The counts
include address conversion, null handling, and the effect of node stride on indexing and validation.
For example, to sample one scaled Merkle process on the same kind of performance core:

```sh
cd benchmarks/pointer-compression
cc -std=c11 -O2 -fno-lto -DMERKLE -DSHIFT=3 probe.c native.c -o /tmp/merkle-scaled
taskset -c 5 perf stat -e cpu_core/instructions/u,cpu_core/L1-dcache-load-misses/u,cpu_core/LLC-load-misses/u /tmp/merkle-scaled 19
```

## What would have to change in HashLink

The runtime observations below refer to HashLink `79629642`.

- **Allocation.** `gc.c` requests separate page mappings. A base-relative scheme needs a reserved
  range, page allocation and reuse within it, and an exhaustion policy. Choose the representation
  before publishing layouts. Falling back after storing compressed links would require translating
  the live heap. A 32 GiB range also loses space to the guard page, alignment and fragmentation.
- **Tracing.** `std/obj.c` indexes mark bits by machine word. `gc_flush_mark` in `gc.c` reads one
  full pointer for a marked word. Two compressed children can share a word. The collector would
  need slot offsets and encoding information. The same description must drive full, young and
  concurrent scans, relocation, and bulk write barriers. Continue using full pointers for roots.
- **Mutation.** `gc_write.h` stores a pointer-sized value and can shade the previous pointer.
  A four-byte store must first decode the old value when concurrent marking requires it and then
  record the correct card. `gc_concurrent.c` also examines overwritten ranges as full words.
- **Code generation and interop.** JIT field operations in `jit_emit.c` and generated C in
  `HlcTypes.hx` and `HlcFunctionLower.hx` need the same physical layout. Virtual field access in
  `std/obj.c` can expose the address of a slot. Native code that writes through a pointer-to-pointer
  would overwrite the neighboring compressed slot. Opaque native calls in the probe do not test
  binary compatibility with such extensions. Keep externally visible layouts wide or require
  accessors and a versioned ABI. Never truncate a foreign pointer.

A next runtime experiment could start with a single sealed managed type whose two links can
only reference instances allocated inside the reserved region. Keep dynamic, address-taken and
externally visible fields wide. Verify reachability after collections, including old-to-young
writes and concurrent overwrites, before comparing full-program throughput and RSS on Intel
and AMD. The probe alone does not establish a speedup for Haxeon programs.
