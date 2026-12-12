# Checked byte writes in HashLink loops

The FASTA profile attributed about 12% of user CPU samples to the shared byte-write helper. This includes the
bounds check and store themselves. Most calls already stayed in compiled code. The native handles the slow path.

The HashLink assembler now leaves the existing checked write at the call site for natural loops. It computes
loop membership once per function containing a byte write. Other sites continue sharing code to limit startup
cost. The bytecode for FASTA grew from 167,768 to 168,795 bytes (0.6%). No VM or bytecode format change is needed.

## Measurements

Haxeon a66e63e08 before and after the compiler change, HashLink acb9cac4, Linux x86-64 on core 0. Whole-process
medians after one discarded warmup per build, alternating the order of the builds. The machine was busy.
Both FASTA outputs matched their reference SHA-256 digests on every run.

| Workload | Pairs | Shared | Inline | Time saved |
|---|---:|---:|---:|---:|
| Byte writes | 9 | 97.37 ms | 77.85 ms | 20.1% |
| FASTA 2,500,000 | 9 | 644.53 ms | 628.94 ms | 2.4% |
| FASTA 10,000,000 | 5 | 2,618.20 ms | 2,542.39 ms | 2.9% |

The focused release build filled a 65,536-byte buffer 1,024 times, writing the sum of the index and pass number
to each position, then checked the final byte sum of 8,355,840. FASTA used the cross-language runner's development
build settings and captured stdout. Peak RSS stayed within 0.2 MiB of baseline on both FASTA sizes.

The byte-view regression checks one inline store in a function that also writes outside the loop. It verifies
truncation to eight bits, aliasing and catchable errors at both ends of a view with valid backing storage beyond it.
