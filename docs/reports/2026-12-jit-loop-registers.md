# SysV x86-64 JIT loop registers

HashLink 209c7673 enables three independent optimizations in the SysV x86-64 JIT.
The default `HL_JIT_REGOPT` mask is 117. Use 5 for the previous allocator or 0
to disable all five policies. Windows and AArch64 retain their previous behavior.

| Bit | Policy |
|---:|---|
| 1 | Save eligible loop values around infrequent returning calls |
| 4 | Allocate low-pressure loop phis in registers |
| 16 | Avoid spilling live values solely to set up a non-returning call |
| 32 | Load nonzero floating-point loop literals into unused registers at entry |
| 64 | Copy scalar values between XMM registers with MOVAPS |

On a terminating path, the argument shuffle can overwrite a live register
because execution never continues after the call. Parallel moves still handle
cycles. The allocator keeps the previous behavior for debugger sessions and
functions with exception handlers.

Literal reuse runs after normal allocation. It excludes registers used anywhere
in the function, incoming argument registers and the backend's scratch temporary.
Only register-resident literals with matching types and bits can share a load.
Functions with returning calls, handlers or an active debugger skip the change.
MOVAPS replaces register copies only. Each register holds one scalar, so copying
the upper lanes removes a dependency on the previous destination. Loads and
stores retain their scalar width.

## Measurements

The same size-0 bytecode from Haxeon 85481455f ran under HashLink 1f22fb43
and 209c7673 on Linux, Intel Core Ultra 9 285H, pinned to CPU 3. Each pair
alternated order after one warmup per VM. All output hashes matched the
five-language run. The two numerical workloads had nine timed pairs.
Load rose from 17.4 to 19.7 on 16 logical CPUs, so small wall-time changes
are uncertain.

| Median elapsed ms | Before | After | Change |
|---|---:|---:|---:|
| nbody | 429.4 | 403.0 | −6.1% |
| spectral-norm | 348.1 | 276.7 | −20.5% |

Seven separate pairs measured user-mode performance counters with perf stat.
Values are medians in millions. The four other workloads changed by less
than 1% in cycles.

| Workload | Cycles before | Cycles after | Instructions before | Instructions after |
|---|---:|---:|---:|---:|
| binarytrees | 2066.9 | 2078.8 | 9521.7 | 9521.7 |
| nbody | 960.7 | 900.7 | 4496.8 | 4496.8 |
| spectral-norm | 769.8 | 612.4 | 5129.1 | 4329.1 |
| fasta | 1358.0 | 1357.8 | 2395.7 | 2395.7 |
| merkletrees | 654.5 | 652.7 | 2358.9 | 2358.9 |
| lru | 272.7 | 272.4 | 733.1 | 733.1 |

A separate five-round check on spectral-norm isolated the effects in the
same VM. The two matrix loops each went from two stack values to zero.
Disassembly showed the array pointer staying in a register across its null
and bounds checks. Two constants loaded at entry replaced three loads per
inner iteration.

| Mask | Enabled changes above mask 5 | Median user cycles in millions |
|---:|---|---:|
| 5 | None | 769.7 |
| 69 | XMM copies | 663.2 |
| 85 | XMM copies and terminating calls | 633.8 |
| 101 | XMM copies and loop literals | 628.1 |
| 117 | All three | 612.5 |

The six [allocator microbenchmarks](../../benchmarks/jit-regalloc/README.md)
matched Haxe Eval for the small inputs. The paired run used 30 million iterations
and five pairs under load. The new native rotation test and loop constant fixture
passed with and without AVX for masks 0, 5, 21, 37, 69 and 117.
