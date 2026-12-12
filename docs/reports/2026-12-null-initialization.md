# Removing redundant null initialization

The tree constructors wrote null into both child fields of every leaf, although allocation already cleared
them. The IR pass now omits those writes on known managed objects when it can prove the field is still null.
A parent allocated before recursive calls still needs both stores and both barriers. The calls can trigger
a collection before the parent receives its children.

## Effect of the compiler change

Nine rotating rounds on CPU 0 after a warmup, first input from `benchmarks/cross-lang`, Linux x86-64.
Both compilers were built from 21989a89c, one with the null store change. Both used HashLink 3b442992.
Times are whole-process medians in milliseconds. Peak RSS differed by less than 0.3 MiB in every pair.
The last two columns come from separate runs with `HL_GC_MEASURE=2` and sum the collector's
`stores_single` counts across collection intervals.

| Program | Backend | Before (ms) | After (ms) | Stores before | Stores after |
|---|---|---:|---:|---:|---:|
| binarytrees | JIT | 1096.3 | 1061.3 | 136,664,423 | 67,982,695 |
| binarytrees | AOT | 1081.8 | 1051.9 | 134,212,862 | 66,756,904 |
| merkletrees | JIT | 379.2 | 368.8 | 29,971,817 | 14,898,537 |
| merkletrees | AOT | 365.7 | 361.0 | 26,836,853 | 13,331,061 |

## Collector experiments

With the original compiler, three rotating rounds compared the default collector with `HL_GC_YOUNG=1`.
The warmup used `HL_GC_YOUNG_VERIFY=2` to check young collections against a full mark.

| Program | JIT default (ms) | JIT young (ms) | AOT default (ms) | AOT young (ms) |
|---|---:|---:|---:|---:|
| binarytrees | 1105 | 1668 | 1104 | 1649 |
| merkletrees | 381 | 579 | 365 | 576 |
| lru | 128 | 131 | 120 | 114 |

Peak RSS on binarytrees rose from about 96 to 112 MiB in both backends. LRU at this input triggered
no young collections. These results favor keeping young collections opt-in.

A scratch VM raised the fixed-page thread-local refill from 4 to 16 KiB. Five alternating JIT pairs with
the optimized compiler gave 1064 vs 1047 ms for binarytrees, 368 vs 365 ms for merkletrees and 126 ms for
both LRU builds. The small differences do not justify increasing the bytes reserved per thread and size
class across all workloads. The refill policy stays unchanged.

## Five-way comparison

Median milliseconds and maximum RSS in MiB (parentheses), nine rotating rounds after one warmup, CPU 0,
size 0. The comparison used Haxeon 3ab1f8f72, HashLink 3b442992, stock Haxe on the same VM, .NET 9 and
Dart AOT. The Haxeon compiler produced development bytecode and release C with inline allocation.
The other three configurations reused the existing builds of the same benchmark sources. Each program
passed its expected-output tests. All five configurations produced the same whitespace-trimmed SHA-256
digest per timed input. Machine load went from 6.1 to 7.7 on 16 logical CPUs. These are local results,
and small differences may reflect concurrent work.

| Problem | Haxeon JIT | Haxeon AOT | Haxe/HL | C# | Dart AOT |
|---|---:|---:|---:|---:|---:|
| binarytrees | 1084.9 (96.3) | 1076.9 (95.8) | 1184.0 (96.1) | 1845.7 (92.8) | 1107.4 (80.8) |
| nbody | 431.7 (7.3) | 406.4 (6.8) | 1541.7 (7.8) | 397.5 (24.7) | 404.4 (6.1) |
| spectral-norm | 351.6 (7.5) | 273.4 (7.0) | 735.3 (9.1) | 321.7 (26.2) | 266.7 (6.2) |
| fasta | 628.6 (7.6) | 585.3 (6.8) | 739.1 (7.8) | 654.7 (109.2) | 650.5 (9.2) |
| merkletrees | 373.6 (77.9) | 366.5 (79.2) | 390.0 (78.4) | 822.6 (75.1) | 301.1 (56.4) |
| lru | 127.3 (7.3) | 118.6 (6.7) | 150.9 (7.8) | 257.1 (27.1) | 202.3 (9.2) |
