# Generic call invalidation

`GenericEditMain` measures a fresh compiler and a sequence of edits in the same process. One library
declares generic methods. Each caller is in a separate module and requests the same specialization.
A body edit alternates which argument the method returns. A signature edit adds an optional argument.
Both edits preserve the program's ability to compile.

From the checkout root, with the local SDK installed, build the benchmark against the compiler sources
being measured. Keep the bootstrap compiler, SDK and benchmark source fixed across revisions.

```sh
export HAXEON_SDK="$PWD/out/sdk"
mkdir -p out/bench
out/sdk/bin/hl bootstrap/compiler.hl --target=hl --entry=GenericEditMain \
  --root=src --root=lib/portable --root=benchmarks/query-stages --root=stdlib \
  --output=out/bench/generic-edit.hl benchmarks/query-stages/GenericEditMain.hx
out/sdk/bin/hl out/bench/generic-edit.hl 100 200 6
out/sdk/bin/hl out/bench/generic-edit.hl 100 200 0
out/sdk/bin/hl out/bench/generic-edit.hl 1 1000 6
```

The arguments give caller count, total generic method count and number of body edits before the
signature edit. The first run stresses fan-out. The second isolates the signature edit. The third
stresses declaration analysis with little work to save in callers. Use one process per sample and
rotate revision order between repetitions.

Output columns are build kind, elapsed milliseconds, number of caller functions retyped, bytes
allocated, major collections and microseconds spent marking. Cold time includes compiler creation,
source registration and the first compile. Warm time covers source update and compilation.
Process startup, output formatting and executing the generated program are outside the timed interval.
Semantic indexing and live patching are off. The regression tests in `GenericCallContractMain`
separately check execution and fresh-build equivalence.

Compare medians of individual edits and of the complete warm sequence. An edit that allocates less
can shift a collection to a later edit. Check the collection counts before interpreting an isolated
spike. Every signature edit should retype all callers. For this closed specialization the body edit
should retype none.

## Cold builds with parameter writes

The methods above contain no assignments to parameters. To exercise the reference table shared
between contract printing and typing, build `GenericWritesMain` with the same compiler and SDK.

```sh
out/sdk/bin/hl bootstrap/compiler.hl --target=hl --entry=GenericWritesMain \
  --root=src --root=lib/portable --root=benchmarks/query-stages --root=stdlib \
  --output=out/bench/generic-writes.hl benchmarks/query-stages/GenericWritesMain.hx
out/sdk/bin/hl out/bench/generic-writes.hl 500 500
out/sdk/bin/hl out/bench/generic-writes.hl 500 1
```

The first argument gives the number of generic declarations. The second gives the number called
from the entry point. The compiler also checks uncalled generic declarations for errors.
Each run prints cold milliseconds, bytes allocated and the number of specializations typed.
The benchmark checks the last column against the requested call count.

## CI work counts

The `compiler-guards` workflow runs `GenericEditMain 100 200 6 --check-counts` and prints the
measurements in the job summary. The check requires one shared specialization on every build,
all 100 callers on the cold build and signature change, and zero callers on each body edit.
Wall time and GC counters are informational. Omit `--check-counts` when comparing historical
compiler revisions that predate independent specialization rebuilding.

## Repeated specialization removal

`GenericChurnMain` runs one plain compiler session through four versions of the same caller.
The reachable specializations of `Lib.pick` change from none to Int, both Int and String,
String alone, and back to none. Inlining is disabled so the definitions remain observable.
Each edit checks the exact count and compares HashLink bytes with a separate fresh build
of the same source. The program fails on either mismatch.

```sh
export HAXEON_SDK="$PWD/out/sdk"
mkdir -p out/bench
out/sdk/bin/hl bootstrap/compiler.hl --target=hl --entry=GenericChurnMain \
  --root=src --root=lib/portable --root=benchmarks/query-stages --root=stdlib \
  --output=out/bench/generic-churn.hl benchmarks/query-stages/GenericChurnMain.hx
out/sdk/bin/hl out/bench/generic-churn.hl 500 2>out/bench/churn.log
HL_GC_CENSUS_PAGES_ONLY=1 out/sdk/bin/hl out/bench/generic-churn.hl 500 --check-reuse 2>out/bench/churn-checked.log
```

The argument is a cycle count, defaulting to 500 (2,000 edits). The optional flag enables
reuse checks and IR verification in the warm compiler. Each heap census collects first.
Compare `churn-100` with `churn-2000` after both roots have disappeared. Inspect the live bytes
and the type counts for `SourceFile`, `ModuleState` and `IrFunction` in the full census.
The pages-only run omits type counts. Timing includes collection and cannot establish edit latency.
