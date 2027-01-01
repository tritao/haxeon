# 26. Debugging optimized and AOT builds: the C compiler writes the debug information, and inlining is split by purpose

Date: 2026-12-05

## Status

Proposed.

## Context

**JIT builds** are debugged by `haxeon debug-adapter` (`src/editor/debug/`), which the VS Code extension starts: it reads
the module's debug sections, speaks HLD3 to the VM (`docs/internals/HLD3_DEBUG_PROTOCOL.md`), and on Linux traces every
thread of the program and stops them together. A build for a debugger (`haxeon run --debug-port`) compiles without
inlining, as `--no-inline` does: the HL debug sections map each opcode to one source position and know nothing of inlined
calls, so a function breakpoint on an inline function found no function to stop in, and an inlined body showed no frame.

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
3. **Inlining is split by purpose.**
   - Inlining that only saves a call is left to the C compiler in AOT builds: the callee is emitted as a C function the
     C compiler may inline, which then records the inline frame itself (`DW_TAG_inlined_subroutine`, or its PDB
     equivalent). The debugger shows the inlined function as a frame, with its locals, at full speed.
   - Inlining that enables an IR rewrite stays in the IR: when the inlined body lets a later pass remove an allocation,
     a box or a dynamic call, fold a constant argument or devirtualize. Its rows keep the inlinee's source positions,
     so breakpoints on its lines bind and stepping follows them, and its locals are named as in 2.
   - The inliner records, for each call it inlines, which of the two it is; the rule for the second is settled by the
     measurement of step 0, not guessed.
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
   | optimized with debug info | `-O2`, full debug info | rewrite-enabling only | call-only inlining | frames from both records; a local the optimizer removed shows as optimized out |
   | release | `-O2 -g1` | rewrite-enabling only | call-only inlining | backtraces and lines, no variables |

   The development mode is what `haxeon run` and the extension's debug launch build; the second is a build mode of its
   own, for debugging what ships.
7. **The extension launches AOT builds** through a native debug adapter with the scripts of 5 loaded: lldb-dap on Linux
   and macOS, the Visual Studio debugger (natvis) on Windows. A launch configuration names the backend; breakpoints,
   stepping and variables come from the native adapter, not from the HL debugger.

## Order

0. **Measure what IR inlining buys.** Self-compile and the benchmarks with and without IR inlining, on the JIT and on AOT
   release builds, and the share of inlined calls a later pass rewrites. This sizes 3 and settles its rule.
1. **Named C locals, scopes as C blocks, named struct fields** (decision 2), in every build mode, if a release build
   compiles to the same speed; otherwise development and optimized-with-debug-info only. A gdb and lldb batch test
   stops in a program and checks locals by name, a local out of scope, and a field by name.
2. **Debugger scripts** (decision 5): gdb and lldb first, natvis with the Windows launch. The test of 1 checks a String,
   an array, an enum with a payload and a `Dynamic` value print as Haxe values, and a backtrace through a C native.
3. **The AOT launch in the extension** (decision 7), with a scenario in `test-vscode-debug.cjs` on Linux. Done: the
   extension builds with `haxeon run --aot` and starts lldb-dap, gdb (which the decision did not name, for systems without
   lldb-dap) or the C/C++ extension's debugger.
4. **The inlining split** (decision 3) in AOT builds, by the rule step 0 settles.
5. **Inline frames in Haxeon's debug information** (decision 4): the HL debug section and the HL debugger's frames
   first, then `--debug-port` keeps inlining (the inline-function scenario then stops in an inlined copy), then the AOT
   table, the stack traces and the frame decorators.

Each step lands alone, with its tests in the debug suites.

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
