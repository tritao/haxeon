# 6. Whether the compiler's source may require Haxeon

Date: 2026-11-18

## Status

Done (2026-12-28): the compiler's source requires Haxeon; see the last amendment. Accepted as the direction on 2026-11-19. The
text below is the reasoning and the gates as they were then.

ADR 0003 §12 is about which compiler *builds* the shipped worker. This ADR is about the *source*: whether it may stop
compiling with stock Haxe, so that it can use Haxeon-only language and library features.

## Context

The compiler's source compiles with both the pinned stock Haxe (`.tools/haxe`) and Haxeon:

- **Stock Haxe builds** the bootstrap's seed only when the checked-in compiler can no longer build the sources (`haxeon dev
  bootstrap` falls back to it), and runs the bootstrap driver (`build.HaxeonBuild`) in its interpreter.
- **Haxeon builds** the CLI the native build publishes, the development tools (`haxeon dev tool-path`, `ToolArtifacts`), among
  them the test driver and the test mains it runs, the checked-in release bootstrap (`bootstrap/compiler.hl`, ADR 0003 §12)
  from the one before it, and, in the self-hosting check, itself to a fixed point. The tools build with the checked-in compiler, which is pinned, so an edit does not
  rebuild the builder first; a tool build costs fewer instructions than with stock Haxe (gate 4). The pre-push hook and CI check
  that the checked-in compiler still builds the sources (`bootstrap-loads`), so the change that breaks it refreshes it (gate 2).
- **The cost of keeping both:** code forks by build (`#if haxeon` in seven files, among them `HlWriter` and
  `SemanticAssembly`), general-purpose code lives in the portable root (`lib/portable`), the Haxeon stdlib is out of the
  compiler's reach (ADR 0003 §12), and code is written to the common subset, including where Haxeon is stricter than Haxe
  (null narrowing through a `Bool` temporary or a map read).

The question came up from compiler performance (2026-11-18): could Haxeon-only features such as structs and bitfields give
the compiler native-like memory behaviour? An allocation census of the compiler compiling itself (Haxeon-built, release,
4.99 GB allocated) answers part of it:

| Allocated as | Share |
|---|---:|
| array storage | 34% |
| untyped buffers (`Int`/`Float` array storage, string characters, map index arrays) | 27.5% |
| map storage | 13% |
| `String` objects | 6% |
| all of the compiler's own record types (`SourceSpan`, `IrInstruction`, `Token`, `Located`, ...) | about 15% |

Most of the memory is containers: a new map or array per function per pass, operand arrays per instruction, maps
regrowing from small sizes, and strings built as keys. That is fixed by data layout that plain Haxe already expresses: ids
instead of objects, tables indexed by id, reusable per-function contexts, interned types and symbols. Value types address
the records, the smaller part, and only once arrays hold them inline: today a struct is stored inline in fields but boxed
as an array element, local, parameter or return (`docs/design/STRUCTS.md`).

## What requiring Haxeon would buy

- **Language features in the compiler:** structs (with inline `Array<S>` once it exists), `Hashable` structs as map keys
  (a `(block, slot)` key without building a string), payload-free enums as scalar tags, closed flags, fixed arrays, struct
  bitfields when they exist.
- **The Haxeon stdlib:** the runtime library and typed maps. Allocation regions (ADR 0004 §6) do not need this: that ADR
  already reaches them from the stock-built compiler through `@:hlNative`, and they are built on the fork's owner pages
  (`hl_gc_owner_live_count`, `hl_gc_owner_release`); the per-thread current owner and the stdlib `Region` are not yet
  implemented.
- **One source:** no `#if haxeon` forks, no common-subset workarounds, no `lib/portable` for portability's sake.
- **Dogfooding:** compiler performance work drives the language and runtime features users get.

## What it would cost

- **Bootstrap without stock Haxe.** The checked-in release bootstrap becomes the only seed: every source change that
  needs a newer compiler needs the seed refreshed first, as rustc's stage0. Refreshing must be routine and pinned by hash
  (ADR 0003 §12 leaves this open), and a miscompile that breaks the compiler must be recoverable from the previous seed.
- **An independent oracle.** Today a stock-built compiler can be compared with the Haxeon-built one. Without it, the
  self-hosting fixed point (stage 2 builds stage 3 byte for byte) catches nondeterminism but not a miscompile that
  reproduces itself. Differential program tests against stock Haxe still check what the compiler produces; they do not
  check the compiler.
- **Tools and tests.** The development tools and the test driver move to Haxeon builds, cached like `tool-path`. Their
  build time is the Haxeon compiler's: 24 s for the server against stock Haxe's 15 s (2026-11-17), less with the compile
  server's incremental rebuilds.

## Decision

The compiler's source moves to Haxeon, because the long-term design of the compiler needs what only Haxeon gives it:
ADR 0003's query engine keeps every phase's output, and an output that is ids and inline values (decision 14 there) is
what makes a large retained session affordable. Plain Haxe can pack a field into an `abstract` over `Int`, but not a
record with an object in it, such as a source span (a file and a range), which is what the compiler's records are made of.

What plain Haxe can do was done first, measured on the compiler's own sources (2026-11-18 and -19): interned names (one
string per identifier) and slim spans (48 to 24 bytes, with reference and generated data in subclasses). A span packed
into an integer was ruled out: it needs a process-wide file table and an explicit release protocol in the compile server,
since the span would no longer keep its file alive. With a struct, a span is `{file, start, end}` inline in the node that
has it, and the file keeps today's lifetime.

## Migration gates

The switch happens when all of these hold, measured, not before:

1. **Structs the compiler can use** exist on HashLink, with a measured gain on the compiler's own workload over the
   plain-Haxe data layout:
   - a struct passed as a local, parameter or return value is not boxed (today it is, so a span struct would allocate
     more than the span object it replaces);
   - inline `Array<S>`;
   - `Hashable` struct keys in maps.
2. **The seed is routine:** pinned by hash and fetched (or rebuilt), refreshed by one command, with a documented recovery
   from a broken seed.
3. **The oracle is replaced:** the self-hosting fixed point in CI, plus a check that the compiler built by the previous seed
   and by itself produce the same output for the program suites.
4. **The development loop does not regress:** tool and test-driver builds through the compile server are no slower than
   with stock Haxe today.

Until then, compiler performance work stays in plain Haxe (data layout, ids, reusable contexts, `abstract` over `Int` for
packed fields), so it helps both builds. New compiler code is written so that the switch is mechanical: records that will
become structs are immutable and compared by value, never by identity.

Order: gate 1 is language and runtime work and comes first; gates 2 and 3 are build work and can go in parallel; gate 4 is
measured last. The first compiler records to become structs are `SourceSpan`, the IR operand, and the interned symbol and
name ids of ADR 0003 decision 5.

## Amendment: stock Haxe builds only the seed (2026-12-09)

Until the switch, stock Haxe has two jobs left, and the dual-build rule covers only what they reach:

- **The seed:** `compiler.tools.HaxeonCompiler`, the one-shot compiler, and so the compiler core (`compiler.*` except the
  compile server's host side) with `lib/portable`.
- **The bootstrap driver:** `build.HaxeonBuild` and the `build` package, run in stock Haxe's interpreter, which binds no
  HashLink natives.

Everything else is Haxeon-only and imports the standard library directly: the compile server, the build client's worker
management, the language server, the watcher, the live host and the development tools. `haxeon dev tool-path --stock-haxe`,
the stock-built tool kept to compare behaviour with, is gone; the self-hosting check's seed-against-stage-1 comparison is
the oracle. The core reaches the host only through `lib/portable`, whose bridges use `std.*` under Haxeon and bind the
natives directly under stock Haxe, so only `stdlib/` and `lib/portable/` declare natives or name `hl.*` types
(`haxeon dev check-host-bindings`, the `host-bindings` suite).

## Amendment: the switch is made (2026-12-28)

`src/` and `lib/portable/` no longer compile with stock Haxe, and nothing checks that they do. `bootstrap/compiler.hl` is the only
seed. The full type check (`type-check-all`) runs in Haxeon, the CLI no longer falls back to interpreting the compiler with `haxe`,
the Windows CI jobs run the build tool on the VM, and the toolchain bootstrap fetches stock Haxe only when asked. What this gives up
is an independent build of the compiler to compare with; the self-hosting check, the program suite and the differential tests stand
in for it. A broken seed is recovered from an earlier one with `scripts/bootstrap-compiler.sh --seed=PATH`.

Stock Haxe still compiles `compiler.backend.hl.HlStaticLink` and the few modules it reaches, for the VS Code debug adapter, which is
JavaScript ([DEVELOPMENT.md](../DEVELOPMENT.md#what-src-may-use) lists them). The other remaining `#if haxeon` forks are dead code,
removed as their files are touched.

## Amendment: no module of `src/` needs stock Haxe (2026-12-28)

The VS Code debug adapter was the last program stock Haxe built from `src/`. It is now `haxeon debug-adapter`, a role of the CLI's
own program, written in Haxeon in `src/editor/debug/` and speaking the Debug Adapter Protocol over standard input and output; the
extension only starts it. So **0 modules in `src/`** need stock Haxe, against the eleven (with `portable.Lz4`) the previous
amendment kept. `src/import.hx`, `compiler.core.StockArrays` and the forks in `Maps` are gone with it, as are the extension's
JavaScript build of the adapter, its native Node module and the `hashlink-debugger` submodule, whose sources the port descends from.

Its debugger reaches the other process through `runtime.ProcessDebug` (`native/runtime/process_debug.c`). Stock Haxe remains what
programs are compared with, and what builds HashLink's `hlmem` for `haxeon heap inspect`
([DEVELOPMENT.md](../DEVELOPMENT.md#where-stock-haxe-is-still-used) lists the uses).

## Amendment: one standard library (2026-12-28)

`lib/portable` is gone. It existed so that both compilers could build the compiler, and once only Haxeon did, it was a second standard
library beside the first. Its parts are now `std` modules that every program can use (`std.bytes.SegmentedBytes`,
`std.compression.Lz4Block`, `std.fs.FileStamp`, `std.fs.PublishedFile`, `std.process.ShellQuote`), or are replaced by what `std` had
(`BytesBuffer`, `Files`, `FileTree`, `Sha256`, `Guarded`, `Thread`, `Collector`, `std.toml`), or, where only the compiler has a use for
them, are in `compiler.core` (`WideDigest`, `Lz4Scratch`, `TomlDocument`, which reads TOML into the values `haxe.Json.parse` gives).
Only `stdlib/` declares natives (`runtime.StoreNatives`, `runtime.ProcessDebug`).

## Consequences

- The `#if haxeon` forks and the portable-root rule end, the stdlib and value types become available to the
  compiler, and stock Haxe remains only as the reference for the language's semantics in the program tests.
- Until the gates hold, the compiler keeps to the common subset, and stock Haxe remains its bootstrap seed and oracle.
- Unboxed struct locals and parameters, inline struct arrays and struct bitfields are language work users get as well.
