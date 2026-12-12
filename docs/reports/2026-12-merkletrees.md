# Merkletrees and guarded nullable reads

Each internal node reads the hashes of both children, checks that both are present and adds them. The
compiler previously called a checked unboxing helper twice after the checks. The nullable scalar pass
now queries the existing non-null analysis before it splits each value into a presence flag and payload.
It uses the payload directly only if every path to the cast proves that same SSA value non-null.
Checking one child does not prove anything about the other.

## Time and peak memory

Linux x86-64, CPU 0, depth 16, nine rotating rounds after a warmup. The compiler comparison used
41c68debd with and without the change, HashLink 3b442992, development bytecode and release AOT.
Times include process startup. All timed outputs matched the same checksum. The final round of
comparisons ran on a busy machine (load about 28 on 16 CPUs), so small differences are uncertain.

| Configuration | Median ms | Peak RSS MiB |
|---|---:|---:|
| Previous JIT | 368.9 | 78.0 |
| New JIT | 362.4 | 78.0 |
| New JIT with 36 MiB GC trigger floor | 368.7 | 50.7 |
| Previous AOT | 358.7 | 79.0 |
| New AOT | 327.7 | 79.0 |
| New AOT with 36 MiB GC trigger floor | 341.9 | 55.5 |
| Dart AOT | 302.2 | 56.3 |

An earlier nine-round comparison at load 6.3 measured 362.5 to 329.9 ms for AOT and 369.2 to 363.9 ms
for JIT. The speedup is consistent across the two runs. The compiler change leaves peak memory about
the same. Setting `HL_GC_MIN_TRIGGER=37748736` on this process lowers the default 64 MiB minimum
allocation between major collections to 36 MiB. That saves about 24 MiB on AOT at a cost of 14 ms.
The best tradeoff depends on the live set, so the runtime default stays unchanged.

## Layout experiment

The native node is 40 bytes. It has an 8-byte type pointer, two nullable 32-bit integers (each with a
presence flag and padding), and two 8-byte child pointers. Reordering cannot fit all those values into
32 bytes without encoding some information elsewhere.

A scratch program used the benchmark-specific fact that a leaf always has value 1. It stored the leaf
and hash-presence bits in one integer, reducing the node to 32 bytes. In six rotating runs the modified
program took 291.5 ms AOT versus 340.4 ms for the unchanged source with the compiler optimization.
Peak RSS fell only from 79.2 to 77.2 MiB. The changed program also performs different work, so that
difference cannot be attributed solely to node size. This representation would lose information for
arbitrary nullable integers. The benchmark source and the compiler's field layout remain unchanged.

## Compact nullable field layout

Adjacent managed nullable scalars of equal width can share the alignment padding before their payloads.
The compiler now places their presence bytes together, keeping the payloads in declaration order. Groups
stop at the payload width in bytes, a change of width, an ordinary instance field or the end of a class.
Each field still has a separate flag and its entire declared payload. This works for arbitrary values, including
zero and the full signed integer range. The layout of value types and native records is unchanged.

A Linux x86-64 test retained one million linked records with four adjacent `Null<Int>` fields and a next
pointer. It initialized the fields to the index, null, the negative index and the index plus one, then checked
the list and counted the records. C compile-time size assertions confirmed a decrease from 48 to 40 bytes per
record. The four flags occupy one four-byte group. The layout previously spent twelve bytes on padding
before the integers and now spends four bytes before the pointer.

Nine rotating rounds on CPU 0 after warmup, HashLink 3b442992, comparing 489f1146e with the layout change.
The machine was shared, with a load around 11 on 16 CPUs. Times are local medians and RSS is the maximum.

| Workload | Mode | Before ms | After ms | Before MiB | After MiB |
|---|---|---:|---:|---:|---:|
| Million records | JIT | 58.0 | 52.6 | 53.1 | 45.5 |
| Million records | AOT | 55.5 | 47.3 | 52.8 | 45.2 |
| Merkletrees depth 16 | JIT | 362.9 | 362.9 | 78.0 | 77.9 |
| Merkletrees depth 16 | AOT | 328.3 | 328.7 | 79.1 | 79.2 |

Merkletrees still needs 40 bytes per node. The two flags and two integers take 12 bytes together, and
the first child pointer requires four bytes of alignment padding. The unchanged benchmark therefore
shows no measurable gain. The 32-byte prototype above remains a separate experiment.

## Mixed nullable scalar fields

The compiler can also share the space before the first payload across different widths.
At a known four-byte boundary, one presence byte before an Int or Float leaves room
for at least three more flags. The planner moves only complete adjacent groups into
that space and retains payload order for reflection. It starts conservatively after
an inherited layout because a derived field can reuse its base class's trailing padding.
Native layouts and value classes keep their ABI.

[NullableRecords.hx](../../benchmarks/gc/NullableRecords.hx) retains a million linked
records, then checks each temperature, count and nullable boolean. On Linux x86-64
the record previously occupied 48 bytes. With the three flags together it occupies
40 bytes. This also brings it within the VM's five-word inline allocation limit.
The timing includes both effects.

| Backend | Previous ms | Revised ms | Previous peak MiB | Revised peak MiB |
|---|---:|---:|---:|---:|
| JIT | 60.39 | 52.91 | 53.11 | 45.48 |
| AOT | 57.61 | 48.07 | 52.79 | 45.18 |

The comparison used ac1fa0337 with and without the planner change, HashLink 79629642,
release builds, and inline allocation enabled for C. After one warmup, eleven rounds
rotated all four configurations on CPU 3 of an Intel Core Ultra 9 285H. Times are median
process wall times and memory is the maximum reported by GNU time. The machine was
busy (load 17–20 on 16 logical CPUs), so treat the timings as local estimates.

C size assertions confirmed both record sizes. The generated C for binarytrees and
merkletrees was identical across the two builds. Binarytrees needs all 24 bytes for
the type and two links. Merkletrees needs at least 34 bytes for those three pointers,
two full integers and two flags, rounded to 40. Reordering alone cannot remove another
word from either node.

## Separated nullable fields

A group of nullable fields can leave unused bytes before its first aligned payload.
The planner now uses those bytes for a later group of presence flags separated by
ordinary 32-bit or 64-bit scalars. It moves the entire group only when it fits.
References and narrow fields stop sharing across groups. Payloads remain in declaration
order, so reflection still lists the fields in that order. Each class plans its own
fields, and native layouts and value classes keep their ABI.

[PointerSamples.hx](../../benchmarks/gc/PointerSamples.hx) models the scalar fields of
`GpuViewport` and adds a link to retain a million samples. Moving the margin flag next
to the pointer identifier flag saved eight bytes per sample, reducing the generated
C struct from 80 to 72 bytes. An additional list with four pairs of a nullable integer
and an ordinary integer, followed by a link, went from 64 to 56 bytes per record.

| Record | Backend | Median time before → after (ms) | Median peak RSS before → after (MiB) |
| --- | --- | ---: | ---: |
| Pointer sample | JIT | 97.12 → 91.99 | 83.84 → 76.09 |
| Pointer sample | AOT | 91.58 → 87.23 | 83.51 → 75.84 |
| Integer pairs | JIT | 70.56 → 65.33 | 68.46 → 60.84 |
| Integer pairs | AOT | 68.65 → 62.24 | 68.04 → 60.47 |

The comparison used `71dba339d` with and without the planner change, HashLink
`55613863`, Linux x86-64 on CPU 3 of an Intel Core Ultra 9 285H, release builds and
inline allocation for C. Each process built and verified the list. After one warm-up,
15 rounds randomized the order of the four configurations. GNU time measured peak RSS.
The machine was shared, so the timings are local estimates. Median minor page faults
fell by about 1,960 per million records on each backend.

### What the tree benchmarks retain

The two tree programs produced byte-for-byte identical release HashLink bytecode and
generated C across the planner change. In separate AOT profiles with `HL_GC_MEASURE=1`,
binarytrees 18 had 24 major collections with median live data of 12.04 MiB and maximum
24.00 MiB at collection. Merkletrees 16 had eight with median 5.12 MiB and maximum
10.21 MiB. Both allocated about 64 MiB between collections. Uninstrumented processes
peaked at 95.81 and 79.05 MiB respectively. Live bytes at collection exclude temporary
objects already unreachable by that point. The process peaks include memory used
between collections and by the runtime. These measurements do not identify how much
of the difference from Dart comes from the object representation.
