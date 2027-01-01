# 26. Debugging optimized and AOT builds: the C compiler writes the debug information, and inlining is split by purpose

Date: 2026-12-05

## Status

Accepted and implemented: steps 0 to 5 are done (see Order).

## Context

**JIT builds** are debugged by `haxeon debug-adapter` (`src/editor/debug/`), which the VS Code extension starts: it reads
the module's debug sections, speaks HLD3 to the VM (`docs/internals/HLD3_DEBUG_PROTOCOL.md`), and on Linux traces every
thread of the program and stops them together. Before step 5, a build for a debugger (`haxeon run --debug-port`) compiled
without inlining, as `--no-inline` does: the HL debug sections mapped each opcode to one source position and knew nothing of
inlined calls, so a function breakpoint on an inline function found no function to stop in, and an inlined body showed no
frame.

**AOT builds** (`hlc`, `docs/design/AOT_BACKEND.md`) are C that a C compiler builds into an executable:

- Each C line is preceded by `#line N "file.hx"` where its source line changes, so the C compiler's line tables (DWARF,
  or PDB with MSVC) name Haxe files and lines: breakpoints by Haxe file and line, stepping, backtraces, `perf` and
  sanitizers work in gdb, lldb and Visual Studio.
- Functions keep their Haxe names (`hx_Point_sum`). A development build compiles at `-O0` with `HLC_EXACT_FRAMES`
  (generated functions are `noinline`); a release build lets the C compiler inline generated functions into each other,
  and the stack traces restore those frames from its inline records (`DW_TAG_inlined_subroutine`).
- Every SSA value is a C local named by its number (`v12`), and object struct fields by their index (`f3`), so a debugger
  shows neither a Haxe local nor a field by its name. A String, an array, an enum or a `Dynamic` box prints as the C
  struct it is. A release build keeps line tables and inline records only (`-g1`), no variables.
- The extension has no launch for an AOT build.

The IR's inliner does two different things. Some inlining only saves a call, which a C compiler does as well at `-O2`.
Some inlining lets later IR passes do what no C compiler can: remove a closure allocation, an enum box or a `Dynamic`
round trip, fold a constant argument, devirtualize a call. Turning inlining off for debugging gives up both, which a
development build can afford and an optimized build cannot.

A native debugger and the HashLink debugger cannot debug one JIT process together: both trace it with ptrace (or the
Windows debug API), and only one may. The fork registers JIT code with gdb's JIT interface (`vendor/hashlink/src/jit_gdb.c`,
an in-memory ELF image of symbols and lines), which names JIT frames in gdb but shows no Haxe locals or values.

## Decision

1. **AOT is the path for debugging Haxe and native code together.** An AOT build is one native process: Haxe functions,
   the runtime and native libraries (NativeKit, a project's C and C++) are frames of the same kind, under one native
   debugger (gdb, lldb, Visual Studio, WinDbg), with one backtrace through all of them and stepping across. Mixed
   debugging of a JIT process is not pursued (see Considered).
2. **The C compiler writes the debug information; Haxeon writes no DWARF or PDB of its own.** What a debugger needs is
   carried by the C that Haxeon generates, so every C compiler turns it into its own format:
   - a Haxe local is one C variable, named after it, assigned at each of its SSA definitions (a reassigned `x` stays one
     watchable `x`); a value no local names keeps its number;
   - a lexical scope is a C block, so a local is visible only where it is in scope, as the HL debugger already shows it;
   - an object struct's fields are named after the Haxe fields, with a suffix where a name would collide with another
     field or a C keyword;
   - functions keep their Haxe names.
3. **Inlining is split by purpose** in AOT builds, release and optimized-debug alike.
   - Inlining that only saves a call is left to the C compiler where the C compiler can do it. The callee is emitted as a C
     function, and the C compiler that inlines it records the inline frame itself (`DW_TAG_inlined_subroutine`, or its PDB
     equivalent), so the debugger shows it as a frame, with its locals, at full speed.
   - Every other inlining stays in the IR. Its rows keep the inlinee's source positions, so breakpoints on its lines bind and
     stepping follows them, and its locals are named as in 2.
   - The rule, settled by step 0 (`IrInlineBudget.admits`, `TargetProfile.cInlinesCalls`): a direct call is left to the C
     compiler when its callee is in the caller's source file (one C file: nothing here builds with LTO, so the C compiler
     cannot inline across files), is not `inline`, is one block of at most 8 instructions, allocates, boxes, casts and makes
     no closure or method call, is given no object, box or closure the caller just made, and returns nothing or a primitive.
     A constant argument does not count: the C compiler folds it. A reference result stays IR-inlined because the passes trust
     a declared non-null return (ADR 0041), which `@:nullSafety(Off)` code can break.
4. **IR-inlined calls are recorded as inline frames in Haxeon's own debug information**, not in the C compiler's: an
   inline-frames section in the HL debug sections (`docs/internals/HLB_DEBUG_SECTIONS.md`), mapping opcode ranges to the
   inlined function and its call site, which the HL debugger shows as frames and binds function breakpoints in; and the
   same table in the AOT module image, which the stack traces and the debugger scripts of 5 read. With it, a build for
   the HL debugger keeps the inlining a build without a debugger has, and `--debug-port` stops implying `--no-inline`.
5. **Values print as Haxe values.** The SDK ships debugger scripts for the runtime's layouts: gdb and lldb Python
   (pretty-printers for String, every array kind, Map, objects, enums and their payloads, `Null<T>`, closures and
   `Dynamic` boxes, and frame decorators that add the frames of 4) and a natvis file for Visual Studio. They read
   layouts the C debug information cannot describe (a `Dynamic` box's runtime type, an enum's tag and payload), not
   ones it can.
6. **Build modes.**

   | Mode | C flags | IR inlining | C inlining | Debugging |
   |---|---|---|---|---|
   | development | `-O0`, full debug info | none | none (`HLC_EXACT_FRAMES`) | exact: every Haxe call a frame, every local live |
   | optimized-debug | `-O2`, full debug info | all but what 3 leaves to C | the C compiler's own | the C compiler's inline frames; a local the optimizer removed shows as optimized out |
   | release | `-O2 -g1` | all but what 3 leaves to C | the C compiler's own | backtraces and lines, no variables |

   The development mode is what `haxeon run` and the extension's debug launch build; the second is a build mode of its
   own, for debugging what ships: `--build-mode optimized-debug` (`haxeon build`, the compiler), `haxeon dev aot
   --optimized-debug`, and `OPTIMIZED_DEBUG` of `haxeon_add_c_executable`. It compiles ahead of time only, for a console
   project or an app of the host, into a tree of its own (`build/OS-optimized-debug/`), and keeps the executable's symbol
   table and uncompressed DWARF. IR-inlined calls show as frames in all three modes (4).
7. **The extension launches AOT builds** through a native debug adapter with the scripts of 5 loaded: lldb-dap on Linux
   and macOS, the Visual Studio debugger (natvis) on Windows. A launch configuration names the backend; breakpoints,
   stepping and variables come from the native adapter, not from the HL debugger.

## Order

0. **Measure what IR inlining buys.** Done (below). Self-compile and the benchmarks with and without IR inlining, on the JIT and on AOT
   release builds, and the share of inlined calls a later pass rewrites. This sizes 3 and settles its rule.
1. **Named C locals, scopes as C blocks, named struct fields** (done, except scopes as C blocks) (decision 2), in every build mode, if a release build
   compiles to the same speed; otherwise development and optimized-with-debug-info only. A gdb and lldb batch test
   stops in a program and checks locals by name, a local out of scope, and a field by name.
2. **Debugger scripts** (decision 5; done, `tools/debug/`): gdb and lldb first, natvis with the Windows launch. The test of 1 checks a String,
   an array, an enum with a payload and a `Dynamic` value print as Haxe values, and a backtrace through a C native.
3. **The AOT launch in the extension** (decision 7), with a scenario in `test-vscode-debug.cjs` on Linux. Done: the
   extension builds with `haxeon run --aot` and starts lldb-dap, gdb (which the decision did not name, for systems without
   lldb-dap) or the C/C++ extension's debugger.
4. **The inlining split** (decision 3) in AOT builds, by the rule step 0 settles. Done, with the optimized-debug mode of 6.
5. **Inline frames in Haxeon's debug information** (decision 4): the HL debug section and the HL debugger's frames
   first, then `--debug-port` keeps inlining (the inline-function scenario then stops in an inlined copy), then the AOT
   table, the stack traces and the frame decorators. Done: sections `5:1` and `5:2`, virtual frames, breakpoints in every
   inlined copy, stepping by inline depth and the inlined functions' variables in the HL debugger; in AOT builds the table
   in `image.c`, the frames in stack traces, gdb's frame filter and lldb's `haxeon-bt` (below).

Each step lands alone, with its tests in the debug suites.

## What the HL debugger shows of inlined code

The frames are rebuilt from the code that runs, so what inlining removed is not there to stop in, as in any optimized build:

- A statement that leaves no instruction has no stop: a bare `return x` of an inlined function, or the rest of the
  caller's line when the call's result is used without another operation. A step goes on to the next line with code.
- A function whose every call was inlined no longer exists: `evaluate` cannot call it. One of which no instruction
  is left (its result unused) takes no function breakpoint.
- The block scopes inside an inlined function are not recorded: its variables are visible in its frame from their
  assignment on.

`--no-inline`, or `inline = false` in the manifest, builds every function as a function again. The inliner does not read
`@:noInline`.

## AOT inline frames

The C compiler's records know nothing of an IR-inlined call, and its line table gives only a file and line, which two copies
of one helper in one function share. The C of such lines is therefore written as a macro's argument after a number of spaces,
which gives each chain a column, and `image.c`'s table maps a function, file, line and column to its chain
(`docs/design/AOT_BACKEND.md`, "IR-inlined frames"). The stack traces, gdb and lldb read it; the code that runs is the same.

Limits, against the HL debugger's frames:

- Inlined frames have names and lines, not variables: an inlined function's locals are not declared in the C.
- No function breakpoint on an inlined copy, and stepping does not treat it as a frame. lldb shows it in `haxeon-bt` only,
  so not in lldb-dap's stack, which the extension uses.
- A PDB records no column, so with MSVC a line inlined twice into one function reads as the first copy's. The Visual Studio
  debugger shows none of these frames.
- The HL VM's stack traces still leave IR-inlined calls out, so an AOT build's have more frames than the JIT's.

## Step 0 measurements

Linux x86-64, GCC, 20 cores, December 2026; the machine was shared (load 1 to 19), so differences of a few percent are
noise. Self-compile: a compiler built with and without IR inlining compiles the same snapshot of `src/` and `stdlib/`,
release, median wall time of 7. Runtime: `benchmarks/cross-lang`, bench size, median of 7.

| Without IR inlining, relative to with | AOT release | JIT release |
|---|---|---|
| self-compile time | +19% (5.39 s vs 4.54 s) | +18% (7.92 s vs 6.69 s) |
| compiler size | -13% (52.2 vs 60.0 MB) | -15% (10.7 vs 12.5 MB of bytecode) |
| binarytrees | -2% | +33% |
| nbody | +33% | +65% |
| spectral-norm | +6% | +67% |
| fasta | +6.5% | +4% |
| merkletrees | +14% | +8% |
| lru | +49% | +46% |

Inlining leaves 26% fewer closure calls and 23% fewer static closures in the compiler's IR. Each inlined call of the
compiler's own build (77,710) and of the six benchmarks (982), by what the call passes and where the callee is:

| Inlined call | compiler, other file | compiler, same file | benchmarks, other file | benchmarks, same file |
|---|---|---|---|---|
| saves only the call | 52.6% | 12.5% | 66.1% | 2.2% |
| constant argument, nothing else | 7.2% | 1.8% | 11.5% | 0% |
| passes a box, fresh object or closure, or dispatches on an argument | 21.6% | 4.4% | 18.3% | 1.8% |

Most inlining only saves a call, but the C compiler cannot do most of it, being across C files. Rules tried on AOT release,
time relative to inlining everything:

| Left to the C compiler | nbody | lru | fasta | self-compile |
|---|---|---|---|---|
| every call that only saves a call | +34% | +41% | +11% | +16% |
| those within one file, of any size | - | +9% | +10% | +18% (CPU) |
| those within one file, one block of at most 8 instructions | -0.7% | +2.8% | -0.5% | +0.7% (CPU) |

The last, plus the reference-result condition, is the rule of 3. It leaves 1.6% of the compiler's inlined calls (1,228 of
78,086) and none of the benchmarks' to the C compiler: measured again with it (minimum CPU time of 11 runs, 9 of
self-compile), the AOT benchmarks are within 1% of inlining everything, the AOT self-compile within 1% (12.05 s vs 11.96 s),
and the compiler's executable is the same size. So few calls gain a C inline frame; the rest of the inline frames a debugger
should show are step 5's.

## Consequences

- Haxe code and native code are debugged together in an AOT build with the platform's own debugger, with no debugger of
  Haxeon's own in the process.
- Debug information follows every C compiler the SDK supports, with no encoder of Haxeon's per format.
- A debugger build of the JIT, and an optimized AOT build, keep the inlining that matters for speed; only a development
  AOT build gives it up, at `-O0` where it does not matter.
- The C that Haxeon generates becomes a debugging interface: local names, scopes and field names are kept stable across
  builds, and a change to the runtime's layouts updates the debugger scripts with it.
- The HL debug sections gain a section, which the HL debugger reads and older readers skip as an unknown section.

## Considered

- **Haxeon writing DWARF and PDB itself.** It could describe everything (Haxe types, split values, inline frames), but it
  is a second encoder per format, has to agree with the C compiler's own records for the same code, and gives nothing
  the generated C and the scripts cannot, except locations for values the optimizer split, which optimized builds of C
  lack as well.
- **No inlining in any build meant for a debugger.** Exact, but a build for the HL debugger, or an optimized AOT build,
  would run code other than the one that ships, at a different speed.
- **Only the C compiler inlines, in AOT builds.** Frames would come for free, but the rewrites inlining enables in the
  IR (allocations, boxes, dynamic calls removed) would be lost: a C compiler does not know them.
- **Mixed debugging of a JIT process**: one native debugger that also understands Haxe frames, through the gdb JIT
  interface and a plugin reading the HL debug sections. It would need a second implementation of what the HL debugger
  does (locals, values, stepping by Haxe lines) inside each native debugger, for a case an AOT build covers.
- **A debugger protocol of Haxeon's own over the AOT process**, as HLD3 is for the JIT. The native debuggers already
  stop, step and read memory; what they lack is names and layouts, which 2 and 5 give them.
