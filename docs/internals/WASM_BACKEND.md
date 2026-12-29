# WebAssembly backend internals

See the [WebAssembly reference](../reference/WASM_BACKEND.md) for build and embedding instructions.

The Wasm backend lowers canonical Haxeon SSA IR. It does not lower from
HashLink registers or put Wasm locals, linear-memory offsets, or table slots
into the language IR.

```text
frontend / typer
      |
      v
canonical Haxeon IR
      |
      +-- SSA interpreter
      +-- HashLink backend
      `-- Wasm backend
            |
            +-- CFG analysis / region structuring
            +-- phi edge lowering / value placement
            +-- linear or GC representation
            +-- target Wasm instruction model
            `-- binary encoder
```

## Executable targets

Haxeon currently emits two executable Wasm targets:

- `wasm32` uses linear memory. Managed references are 32-bit pointers, and
  `WasmLayout` owns object, array, enum, closure, string, and byte offsets.
- `wasm-gc` (also spelled `wasmgc`) uses native WebAssembly GC references,
  structs, and arrays. `WasmGcTypePlan` reserves nominal and recursive type
  groups before function lowering; it does not use `WasmLayout` for managed
  objects.

Both targets share canonical IR, CFG lowering, arithmetic, calls, exceptions,
and the target-independent development function and patch metadata. The GC target uses the
engine's tracing collector for managed references and emits no Haxeon
mark/sweep collector or shadow-root stack. Its ordinary modules need no linear
memory. Linear memory can still be added for raw-memory FFI operations.

The GC type plan covers the currently supported object and inheritance,
enum, array, map, iterator, closure, dynamic-value, string, and byte layouts.
The supported IR subset is still growing; unsupported operations and native
signatures fail explicitly during compilation. `tests/wasm/test-wasm-parity.sh`
compiles shared language fixtures for both targets and checks their results.

String storage remains UTF-8 for ABI transfers. `String.length`, `charCodeAt`,
`charAt` and `substring` use UTF-16 coordinates on both targets, matching
HashLink. Substrings selecting a surrogate half retain it through WTF-8
storage. `haxe.io.Bytes` still counts bytes. The Wasm regular-expression engine
uses UTF-16 match positions and consumes whole Unicode scalars.

## Wasm32 linear memory and collector

Wasm32 modules export `main` and `memory` by default. The runtime uses a
non-moving mark/sweep collector with precise static and shadow-frame roots.
Each aligned heap block has an inline 16-byte header containing its physical
size, state and trace flags, payload-owner pointer, and auxiliary link. For
reference-bearing array or map storage, the link identifies the owner while
the block is allocated; for free blocks it links the free list. Marking
resolves a pointer directly to its header. Sweeping walks the heap, merges
adjacent dead blocks, and rebuilds the free list without an out-of-line
allocation metadata table.

Generated functions publish dense snapshots of live references at allocation
and call safepoints. Shadow frames follow each other on the root stack, each
starting with its size, which is how the collector walks them. A function pops
its frame by setting the stack's top back to the frame's start, during tagged
exception unwinding too. The reserved root area is bounds-checked and traps on
exhaustion. The collector traces known layouts precisely: declared object
fields, active enum payloads, live array elements, map keys and values, closure
receivers, iterator arrays, and the owner retained by a `Bytes.view`. It uses
conservative word scanning only for opaque layouts. Marking is iterative; its
temporary work queue grows linear memory only when required. Normal
allocations collect according to a byte budget, retry the free list, then grow
memory. Reused blocks are zero-filled. `--wasm-gc-stress` collects before each
allocation for collector tests.

`--wasm-memory-stats` adds exports for heap, root-stack, allocation, and
collection counters. The legacy `metadata_base` and `metadata_top` exports
remain temporarily available and report an empty region. Run
`haxeon benchmarks/wasm32-gc/benchmark.hx [samples]` for a non-gating comparison of stress
and budgeted collection, including deep and wide graph tracing.

## Wasm GC references and linear memory

`wasm-gc` relies on Wasm references to keep managed parameters, locals, globals,
and object fields alive. It does not create `__haxeon_alloc`, collector helper
functions, a linear managed object heap, root-stack globals, or
`haxeon.gc.roots` metadata. Its nominal type planner preserves the Haxe object
and enum relationships needed by generated code while Haxe runtime type IDs
remain available for reflection and dispatch.

An ordinary Wasm-GC module exports `main` and does not export linear memory.
The current FFI boundary can add memory when needed: scalar C-native values use
typed Wasm imports, while HXI scalar `@out`/`@inout` slots, strings, fixed
aggregates, and declared byte slices are copied through scratch memory. Returned
native byte pointers and `RawPtr`/`Span` views (such as `NativeArena` or the UI
layout scene store) also read/write linear memory. A GC module that imports
host-owned memory with `--wasm-import-memory` supports two host modes:

- **Host-managed memory (contract v2, or `--wasm-import-memory` without a fixed
  base/contract):** the Emscripten host uses its own native allocator with
  dynamic growth (`-sALLOW_MEMORY_GROWTH=1`) rather than a fixed shared dlmalloc
  arena. The guest allocates explicit FFI scratch chunks via
  `haxeon_runtime.native_alloc`/`native_free` (reusing one 64 KiB warm chunk on
  the fast path and freeing spilled/oversized chunks on call exit).
- **Partitioned linear memory (contract v1):** `--wasm-memory-contract=<path>`
  with a v1 JSON contract reserves `[guest_base, guest_limit)` for guest bump
  scratch, matching Wasm32 hosts.

Allocator statistics (`--wasm-memory-stats`) remain Wasm32-only.

Wasm32 uses a version 1 `--wasm-import-memory --wasm-memory-contract=<path>`
interface for host-owned memory (v2 contracts are rejected on Wasm32). The JSON
contract is validated at compile time and copied into the
`haxeon.memory.contract` custom section. Hosts compare that section with their
own contract before calling the guest.

For hosts using pthreads or AudioWorklets, add `--wasm-shared-memory`.
This requires imported memory and a bounded memory contract (v1 with a fixed
`memory_size`, or v2 with a positive page-aligned `memory_size` maximum). Both
backends encode a shared import with an explicit maximum matching the contract
size; the browser rejects incompatible sharing or maximum limits at link time.
The Haxe guest still runs on one thread: this option permits shared native
host memory, and does not make Haxe objects or its collector thread safe.

Builds default to development metadata; use `--build-mode release` for packaged
or distributed modules (the direct compiler uses `--build-mode=release`).
Development builds emit `haxeon.patch` and `haxeon.patch.slots` custom sections
with stable function identities, semantic signatures, and table slots. Release
builds omit those sections. Wasm32 development builds include `haxeon.gc.roots`;
release builds retain it for the runtime-neutral profile, whose host contract
requires it. Root maps used to generate the collector's stack frames are still
computed for all Wasm32 builds. `WasmBackend.compilePatchBase` and
`WasmBackend.compilePatch` always produce development metadata: the latter
validates replacement artifacts against the semantic ABI and returns a
filtered manifest for atomic host publication.
Wasm32 uses linear-memory closure environments; Wasm GC stores closure
environments in GC-managed structs. Both retain the current function-table
dispatch model.

Wasm exception tags carry the backend's managed exception representation:
linear pointers for Wasm32 and GC references for Wasm GC. Every function is
structured (`WasmStructurer`), those with exception handlers too: a handler is
a merge node whose `block` yields the caught value, the rows its try covers run
in a `try` whose catch branches to that block, and a throw under a handler
branches there directly. The IR graph (`IrBodyGraph` with handler edges) gives
each block its innermost handler. The IR verifier holds every body to what
this needs: reducible control flow, with the handler edges too, one active
handler per block whatever path reaches it, and a handler that begins with its
`Catch` (`IrVerifier.verifyHandlers`). The structurer checks the same facts, as
release builds skip the verifier.

The backend rewrites these catches to the standardized `try_table` encoding on
both targets, each as a catch clause naming the handler's block. Compile with
`--wasm-legacy-exceptions` to keep the legacy `try`/`catch` encoding for
runtimes without `try_table`, such as WAMR's interpreter.

## Runtime-neutral profile

`--target=wasm32 --wasm-runtime-neutral` selects an opt-in profile for hosts
without Wasm exception handling that meter execution (for example a WAMR
host). It does not change default `wasm32` or `wasm-gc` output.

- The module carries a versioned `haxeon.runtime.profile` custom section
  (`WasmRuntimeNeutralProfile`) and keeps `haxeon.gc.roots`. It has no Wasm
  exception-handling tag section.
- Exceptions use the `pending-global-v1` protocol: a throw sets a pending flag
  and a rooted payload global, calls check it before using their results, and
  handlers receive and clear it. An exception nothing handles traps with
  `unreachable` at the exported boundary and leaves the pending state set; the
  exported `haxeon.exception.pending: () -> i32` reads it, so after a trap a host
  tells an unhandled exception (1) from a fuel refusal or a fault (0). Each
  export clears the state when called. A trap in the start function cannot be
  classified this way, since the instance does not exist yet. Runtime bounds
  failures use the same state.
- Fuel: the module imports `haxeon_host.fuel_charge: () -> i32`. The host
  consumes one unit and returns 1, or returns 0 on exhaustion or interruption,
  and the guest then traps with `unreachable` outside Haxe exception dispatch.
  Generated functions charge at entry and at loop back-edges. The linked C heap
  and crypto runtime charge at function entry and inside their loops.
- The start function runs during instantiation and is charged too, so a host
  needs a separate initialization budget.

`tests/wasm/test-wasm-backend.sh` checks the import signature, the profile and
root sections, the absence of the tag section, throw, catch and rethrow, the
pending state after an unhandled exception and after fuel traps, and fuel traps
at entry, back-edge and start. `tests/wasm/test-wasm-parity.sh` runs every
corpus program that throws or catches in the profile too. Only Node execution is tested here.
WAMR AOT has not been run against this output, and exception propagation
through a host callback that re-enters Wasm is untested.

## Building and testing

Bootstrap the pinned local compiler tools once:

```sh
./scripts/bootstrap-tools.sh
```

Run the focused backend tests and Wasm32/GC parity suite:

```sh
./tests/wasm/test-wasm-backend.sh
./tests/wasm/test-wasm-parity.sh
./tests/wasm/test-wasm-parity.sh --filter '^std-mapped-file$'   # one program, in seconds; the censuses run without --filter
```

The command-line compiler accepts `--target=wasm32` and `--target=wasm-gc`:

```sh
scripts/haxeon dev run compiler.driver.CompilerMain \
  --target=wasm-gc --output=out/main.wasm --entry=add \
  --root=stdlib --root=tests/programs tests/programs/add.hx
```

The driver supplies `haxeon` and `target=<target>` to every build. `wasm32`
adds `wasm` and `wasm32`; `wasm-gc` adds `wasm` and `wasmgc`. The HashLink
target adds `hl`, `sys`, `target.sys` and `target.threaded`. Project defines
can be added with repeated `--define=NAME` or `--define=NAME=value` options.
Target defines are reserved and applied after project defines so the selected
backend stays authoritative.

The same compile can publish the verified target-neutral IR container with
`--ir-output=out/main.hir`. HIR is versioned, preserves SSA value identity,
CFG edges, semantic runtime declarations, and typed native contracts, and can
be decoded independently before Wasm or HashLink lowering.

## Architectural invariants

- Haxeon IR owns semantic types and operations.
- Backend lowering owns physical representations.
- Wasm encoding owns binary sections and opcodes.
- Wasm32 root maps come from SSA reference types and liveness, not native-stack
  scans; generated shadow frames form the runtime root chain.
- Runtime ABI decisions use semantic declarations, not byte offsets.
- Patch decisions use `RuntimeAbi`, not Wasm code offsets.
- Control flow is always structured; a body the structurer cannot place fails
  the IR verifier, not a slower lowering.

## Module size

After lowering, `WasmOptimizer` and its helpers shrink every body, and a few passes then work on the whole module:

- `WasmStructInitialization` makes a GC object with its fields in one `struct.new` instead of a default object and a `struct.set` each.
- `WasmLocalCoalescing` lets locals that are never live at once share a slot, a copy and its source first.
- A cast goes when the static type already proves it. A cast of a Dynamic value to `eq` stays, since a foreign host reference must trap there.
- `WasmFailureOutlining` shares the failing end of runtime checks.
- `WasmIndexPlan`, in release modules only, leaves out functions and types nothing reaches, and gives the most used ones the lowest
  indices, which take fewer bytes. Development modules keep their numbering, which patches and tools compare.

The order depends only on the module, so the output is the same for any number of compiler threads.
