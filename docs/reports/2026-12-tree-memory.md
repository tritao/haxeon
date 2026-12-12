# Tree memory and collection pacing experiment

**Status**  HashLink 52880012 reverted the adaptive floor after the larger inputs showed a
throughput regression. The default minimum is again 64 MiB. The same-page mark optimization
from 84005ec2 remains enabled. The measurements below describe the experiment.

HashLink fa03e97b sets the minimum allocation between automatic major collections to half
the mapped heap, clamped to 48–64 MiB. The floor is 48 MiB through 96 MiB of mapped heap,
grows to 64 MiB at 128 MiB and stays there. The heap fraction can still trigger a larger interval.
The allocator applies the floor to its byte and block limits. The floor does not cap process RSS.

`Collector.minimumTriggerBytes()` reports the current floor. Setting it explicitly or passing
`HL_GC_MIN_TRIGGER` in bytes fixes the floor. Use `HL_GC_MIN_TRIGGER=67108864` for the previous
pacing. Young collections, concurrent marking, a positive live ratio and the compiler's explicit
presets keep their previous minimums.

The 64-bit marker also skips the page map when a candidate pointer lies within the page it is
already scanning. Block alignment, valid starts, mark bits and pointer-containing page checks
still apply. Cross-page references follow the existing lookup.

## Size 0

Linux x86-64, CPU 0, development JIT and release AOT. The compiler from ecdcf15a8 produced
the same bytecode and C inputs for all three builds. Each configuration ran one discarded
warmup and nine timed processes. Order rotated and reversed between rounds. All outputs
matched the SHA-256 digest from the five-language run after trimming surrounding whitespace.
The machine was busy (load 13–15 on 16 CPUs), so small timing differences are uncertain.

| Problem | Backend | Previous ms | Pacing alone ms | Both changes ms | Previous peak MiB | New peak MiB |
|---|---|---:|---:|---:|---:|---:|
| binarytrees 18 | JIT | 1073.5 | 1138.6 | 1118.2 | 96.1 | 76.2 |
| binarytrees 18 | AOT | 1062.3 | 1119.8 | 1101.6 | 95.8 | 75.8 |
| merkletrees 16 | JIT | 360.9 | 360.5 | 360.2 | 77.9 | 61.5 |
| merkletrees 16 | AOT | 330.4 | 328.4 | 327.0 | 79.1 | 62.6 |

Times are medians. Peak RSS is the maximum across the nine timed runs. The previous VM was
bc3d4463. Pacing alone applies the floor change to that VM. Both changes reduced peak RSS
by about 21% on all four configurations. Binarytrees took about 4% longer.

## Limits and alternatives

A larger live set makes frequent full collections more expensive. In five alternating AOT
runs of merkletrees 18 the median rose from 1.796 s to 1.941 s while peak RSS fell from
120.9 to 116.8 MiB. One run of each build was heavily delayed. For binarytrees 20 a
single AOT check used 169.3 MiB versus 200.6 MiB and took 8.57 s versus 7.99 s.
The larger inputs give a preliminary estimate of the tradeoff.

A fixed 32 MiB minimum saved more memory but slowed binarytrees 18 by about 18% in a
three-run AOT trial. Adding the previous mark's live bytes to a 32 MiB allowance let a
temporary tree inflate the next allowance, pushing binarytrees above 103 MiB. Returning
to 64 MiB by 80 MiB of mapped heap also lost the memory saving on that workload.
