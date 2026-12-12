# Map compaction and tree benchmark profiles

HashLink 3740c4e5 reuses both backing blocks when removing tombstones leaves capacity unchanged. Live entries move
in insertion order to the same or a lower index, so the forward pass never overwrites an unread slot. It shades the old
values before overwriting them during concurrent marking, clears the vacated tail and records the write. Growing maps
still allocate new storage. A map that has been iterated can still allocate records to translate walk positions.

## LRU peak memory

Peak RSS in MiB, maximum of three processes per cell, core 0, default GC settings. Both VMs were release builds with
the embedded runtime. Each language used the same bytecode on both VMs. The machine was busy, so these checks
address memory and output only. They do not update the cross-language timing table.

| Language | Capacity | Operations | 86c2a9b7 | 3740c4e5 |
|---|---:|---:|---:|---:|
| Haxeon | 100 | 1,000,000 | 76.3 | 7.9 |
| Stock Haxe | 100 | 1,000,000 | 77.0 | 8.1 |
| Haxeon | 1,000 | 3,000,000 | 72.7 | 8.1 |
| Stock Haxe | 1,000 | 3,000,000 | 72.7 | 12.2 |

The hit and miss counts were 97,098 and 902,902 on the smaller input, 301,110 and 2,698,890 on the larger one.
The native map-compaction test checks steady-state allocations directly on small and large tables, then checks
insertion order, live values after collection and a paused walk across rebuilds. The allocation assertion fails on
86c2a9b7. Run it with `bash tests/integration/test-map-compaction.sh` after building the native tests.

## Haxeon tree profiles

Three size-0 processes per problem on core 0 with 3740c4e5, sampled with `HL_PERF_MAP=1 perf record -e cpu-clock:u -F 997`.
The table sums self samples for the same JIT function across processes. These approximate shares cover user CPU time.
They exclude kernel time and scheduler delays.

| Problem | App.make | gc_flush_mark | Traversal |
|---|---:|---:|---:|
| binarytrees 18 | 43% | 29% | 20% in Node.check |
| merkletrees 16 | 53% | 9% | 26% in Node.calHash |

A separate run with HL_GC_MEASURE=1 on 86c2a9b7 recorded 25 and 9 major collections respectively.
After the first collection, 2.1% and 0.3% of young bytes survived. With HL_GC_YOUNG=1 on 3740c4e5,
binarytrees peak RSS rose from about 97 to 113 MiB across three alternating pairs. Merkletrees stayed near 79 MiB.

Next, inspect the generated code for the two branches of App.make. Separate recursive call overhead from node
allocation and field initialization before changing the allocator. Recheck CPU time and RSS on an idle host.
