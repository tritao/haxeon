# AOT backend: C from Haxeon's IR on the HashLink runtime

Status: milestones 1 to 5 are done (`--target=hlc`, the compiler built with `hlc`; see State); milestone 6, values
unboxed across calls, is open. Depends on the columnar IR (`IR_CORE_COLUMNS.md`): the backend reads the inliner's bodies
as `HlLower` does.

## Problem

Haxeon programs run on HashLink's JIT. Platforms that forbid writable code (iOS, consoles) need ahead-of-time code, and
the JIT's code generator is simple: no global register allocation, no instruction scheduling, a call for most runtime
operations. Stock Haxe's HL/C (`hl2c`) translates bytecode to C, register for register. Run on the Haxeon compiler and linked
against our fork it works, but gains little: the workload is runtime-bound (GC, allocation, string and map natives), `-O3`,
`-march=native` and LTO give nothing over `-O2`, and what the bytecode lost (exact types, unboxed values, proofs) the C
compiler cannot recover. The wins have to come from what Haxeon's IR knows.

## Proposal

Haxeon emits C from its own optimized SSA IR, on the HashLink runtime and GC: the same object layouts, type descriptors,
globals, natives and standard library as the JIT, so generated C links against the fork's `libhl.a` and can mix with
bytecode-loaded code later. gcc, clang or MSVC do register allocation and instruction selection. A direct machine-code
backend could reuse the same lowering decisions later; it is not planned.

The target is `--target=hlc`. It is a HashLink target for everything before the backend (defines `hl`, `sys`, `hlc`; the
HashLink IR pipeline; `IrPipelineContext.isWasm()` is false), and differs only in what the backend emits.

## Where it hooks in

After the inliner stage, on the published bodies, exactly where `HlLower` reads them. `CBackendSession` (the session
backend for `hlc`, beside `HashLinkBackendSession` and `WasmBackendSession`) does a plain HashLink assembly
(`HlPlainBuild`: reachable from the entry, `IrSharedRuntimeCalls`, a fresh `HlModuleAssembler`) and keeps the assembler's
symbol table and the program it lowered. That assembly decides everything the runtime sees:

- the type table (`HlCode.types`: objects with field order and prototypes, virtuals, enums, enum tags, functions),
- globals and their types, constants (String literals), natives and their slots, function slots and the entry point.

The C backend reuses those decisions; it never lays out a type itself. `CModule` lowers each function's body to C
(`CFunctionLower`), resolving names through the same symbol table (function slots, global indices, type indices, field
indices), and writes the module's data (below). The bytecode `HlLower` produced alongside is not used except as the
image's function signatures; a later step skips lowering bodies to bytecode for `hlc`. The assembler keeps the program it
lowered for this (`HlModuleAssembler.keepsProgram`), so the C backend sees exactly the functions the slots were given,
after `IrSharedRuntimeCalls`.

Lowering decisions that are semantics, not encoding, must be the same in both backends: which receivers get a null check
(`IrNonNullFacts`), the pseudo-calls that are not functions (`IrReceiverCheck`, `IrReferenceIdentity`,
`IrExactTypeFacts.TEST`, `IrHlFrameStorage`, `IrScalarWordBits`, `IrValueLaneReference`), string literals as constant
globals, nullary enum constructors cached in globals, enum tags as `index + 1`. While both lowerings are young they
share these by calling the same helpers; once the C backend covers the IR, the decisions move into one
`HlLoweringDecisions` that `HlLower` and `CFunctionLower` both read, so neither can drift.

## Static runtime data and initialization

`image.c` holds the module's `hl_code` as tables of numbers (`CStaticCode`): the types with their `hl_type_obj`,
`hl_type_fun`, `hl_type_enum` and `hl_type_virtual` parts, names as UTF-16 units, globals, natives, functions without bodies
and the String constants. The entry point (`hlc_main.c`) turns the types into the runtime's structs, which are zeroed memory,
with one loop per kind, so no bytecode is decoded and nothing is allocated. It then registers each member name with the
runtime and passes `hlc_code` to the fork's own `hl_module_alloc`. The String constants are static objects, which
`image.c`'s `hlc_fill_constants` fills and stores in their globals, with code for their one layout, as a program has
thousands of them. The entry point then calls the fork's `hl_module_init_aot` with the C functions as the module's code:
the same initialization as the JIT's `hl_module_init` (enums, virtuals, enum tags, GC roots, natives, the module
registry), with nothing compiled. A constant already in its global is neither built nor rooted. So field offsets and
natives resolution are the fork's code, not a copy, and the executable never starts the JIT.

The tables hold no pointers. The executable is position independent, so each pointer in initialized data is a relocation
the loader applies before `main`, and the structs written out as C data made 585,000 of them in the compiler: 14 MB of
`.rela.dyn` and the file pages they dirtied. A table names a type, a string or a run of another table by its position, and
`hlc_function_names` names a C function by where its name starts in one pool. What only the linker or the runtime knows (the
function of each slot, the trampolines, and the pointers the files name by stable names) is set by straight-line code in
`image.c`, in functions of 500 assignments compiled without optimisation (they run once, and optimised they triple the
time `image.c` takes), whose addresses are relative to the instruction. New tables must not add
pointers to initialized data; `readelf -r` on the compiler shows one that does.

Two things tie the data to the fork. Field hashes are not a pure function of names: `hl_hash_gen` resolves a collision by
the order names are first registered. The generator computes them by the same rule, in that order (`hlc_member_names`), and
the entry point stops if the runtime gives a name another hash. The structs of `hl.h` and `hlmodule.h` are initialized by
name in `hlc_main.c` (`hl_code` in `image.c`), so a change to their members changes it and `CStaticCode` with them.

What the JIT would have provided the entry point sets itself: `hl_setup.static_call` (how `hl_dyn_call` calls a compiled
function with its arguments in memory) and `get_wrapper` (the function a closure wrapped to another function type calls,
which unpacks its arguments for `hl_wrapper_call`) are generated trampolines, one pair per C calling shape of the program's
function types (and of each with its first argument bound), keyed by the result's and arguments' shapes (`hlc_signatures`
in `image.c`, found by binary search); `resolve_symbol` and `capture_stack` are the stack traces below.

Layout checks: the generated code accesses object fields through C structs and globals at offsets computed by the backend
(`hl_module_alloc`'s rule). With `HAXEON_AOT_CHECK_LAYOUTS=1` (or built with `-DHLC_CHECK_LAYOUTS`), before running
anything, the entry point checks each struct's field offsets
against `hl_get_obj_rt(t)->fields_indexes` and each global's offset against `globals_indexes`, and exits on a difference.
The runtime's own structures (`varray` with its `data` pointer, `vclosure`, `venum`, `vvirtual`) are never copied: the
generated code includes the fork's `hl.h` from the SDK and uses its macros (`hl_aptr`, `hl_vfields`), and enum payloads
are read at the runtime's constructor offsets, so a change in the fork's layouts is a C compile error or a failure of the
check, which the AOT tests turn on. It is off otherwise: it computes the runtime description of every object type, which
otherwise waits for a type's first use.

## The C shape

The sources go to `OUTPUT.c/`:

- `hlc.h`: what every file shares, and only that. What is the same for every program is a real header of the SDK,
  `hlc_prelude.h` (`native/aot/hlc_prelude.h`, copied into the SDK's `include/` by the `haxeon-sdk` target): `#include <hl.h>`,
  the warning pragmas, the section and inlining macros (`HLC_FUNCTION`), `hlc_signature`, `hlc_f64`, the native symbol
  macros (`HLC_SYMBOL`) and the inline allocation helper `hlc_new_sized`. The generated `hlc.h` defines the program's options
  before it includes the prelude (`HLC_INLINE_ALLOCATION` with `CompileOptions.inlineAllocation`) and adds only what
  depends on the program after it: the value array view, which calls the program's own functions. The entry point
  (`hlc_main.c`) includes the prelude for `hlc_signature`. The C build recompiles every file when the prelude is newer
  than its object, as when `hlc.h` is.
- One `.c` file per Haxe source file (each function goes with the source most of its rows come from, so inlined code
  does not move it), so C builds run in parallel and an edit recompiles only the files whose text changed: the writer
  leaves an unchanged file untouched, so its timestamp stays. A compile that keeps no session writes each file as
  soon as its text is made, from a buffer each thread reuses (`CText`, `HlcDirectory`), and so never holds the whole program's C. Measured on the compiler with `hl2c`, per-module files
  build in a fraction of a unity build's time and memory. A module whose C passes about 600 KB continues in
  `Module.part2.c` and so on: a C compiler's time grows with a file's functions, and the largest modules were otherwise
  the build's whole time. Each file starts with the declarations its text uses, found by its identifiers: the typedefs
  and definitions of the structs it names (a struct per object type, fields flattened from the base down, as
  `hl_get_obj_rt` lays them out with no tail padding between a base and its subclass, `f<index>` by HashLink field
  index), the type descriptors, globals and allocation descriptors it reads, the natives it calls and the prototypes of
  the functions it names, each kind sorted by name. So no file parses the whole program's declarations (one header of all
  of them was 3 MB, parsed by each of 517 files), and a declaration's change rebuilds only the files that use it.
- `image.c` (`CImage`): the module's `hl_code` as tables (`CStaticCode`), the slot
  table (function pointers by slot), the generated functions by C name, the layouts to check, and the code that sets the
  pointers the files name (below). It is the one file that depends on table positions.
- `build_id.c`: the build id, the digest of the other sources, which the program reads as `std.process.ProgramIdentity.linked`
  and the compiler names its caches by. It is a file of its own, as every edit changes it.
- `main`: the SDK's `src/hlc_main.c` (`native/aot/hlc_main.c` in the repository), compiled with them: `haxeon_app_run`,
  which the SDK's entry points (`src/haxeon_app.c`, the same an app's development build starts from) call.

Every C name is derived from what it names, never from a table position, so a file's text depends only on what it uses
and an added class does not rewrite the files that do not use it (`CStableNames`):

- functions from their Haxe names (`hx_Point_sum`), readable in debuggers, `perf` and crash backtraces;
- an object type's struct from its path (`hlc_obj_Point`), its descriptor `hlc_t_Point` and its inline allocation
  descriptor `hlc_a_Point`; an enum, virtual, abstract or structure the same with its kind (`hlc_t_enum_Color`), a
  wrapped type from what it wraps (`hlc_t_null_i32`), a function type from a digest of its signature (`hlc_t_fun_…`);
- a global from its name (`hlc_g_Main_count`, a String literal's `hlc_g__string_hello`);
- a native from its library and name (`hlc_native_std_alloc_array`).

A name part longer than 64 characters is cut and given a digest of the whole. Names that come out the same get a
digest of what each item is (a type's fields, a global's type), and items that are the same in that too are numbered in
table order. The names are settled before any C is written: every function is first collected, in slot order
(`CFunctionLower.collect`): it is lowered as it will be written, but with no output, so whatever its lowering uses is
interned (the values' and scalar locals' types, String literal and cached enum constant globals, the runtime header of
the byte fast paths, the typed interface keys, the types allocated inline) and no C name is handed out (`CModule` gives
empty names while it collects). Proofs that only drop checks from the text (non-null facts, loop bounds) are skipped
then. There is one lowering, so collection cannot miss what writing uses; writing then only reads the tables, and a type
or global it would intern still stops the build (`CModule.typeIndex` and the others). While a file is written the names it uses are
recorded (`HlcUsage`: structs, descriptors, globals, natives, allocation descriptors, functions), and its declarations are
made from that record, each kind sorted by name. The descriptors,
globals and natives are pointers (`hl_type *hlc_t_Point`, `void *hlc_g_Main_count`, `void *hlc_np_…`) that `image.c`
defines with a table of their positions, and the entry point sets them from the runtime's tables before anything runs:
a read of one is a load, as the read of the type table or global data pointer it replaces was. Values are `v<id>` by IR
value id.

## Values, calls and the GC

- **Values.** Each SSA value is a C local of its HashLink register type's C type (`int`, `double`, `vdynamic*`, an object
  struct pointer). Phis are locals assigned on the incoming edges, through temporaries when an edge moves several. Scalar
  replaced values and value classes the IR already split stay split: they are just more locals, and the C compiler keeps
  them in registers.
- **Direct calls.** A call whose target the IR knows is a C call to that function, which the C compiler may inline. A
  value-class method is a direct call. Virtual calls load the method from the type's prototype (`vobj_proto`), interface
  calls from the virtual's field table with the `hl_dyn_call_obj` fallback, as the JIT does.
- **Natives** of the VM (`std`, `hl_*`) and of the Haxeon runtime (`haxeon_runtime`, `realtime_*`) are direct C calls, by
  the convention of their libraries' `HL_NAME`: each is declared in the files that call it under a name of its own bound to the symbol
  (`extern ... hlc_native_std_alloc_array(...) __asm__("hl_alloc_array")`), so its C types never meet `hl.h`'s declaration.
  The loader still resolves every native by its `hlp_` symbol and checks its signature, as for the JIT. Natives of other
  libraries, loaded at run time, and every native where the compiler has no asm labels, are called through the pointer the
  loader resolved (`hlc_np_`, copied from its slot at start-up).
- **Closures** are `vclosure`s: static closures allocated once per site, instance closures with `hl_alloc_closure_ptr`;
  a call tests `hasValue` as `hl2c` does. Function values from natives and the JIT are the same structure.
- **Dynamic values.** Scalars stay unboxed by their static type throughout; a value is boxed only where the IR says it
  becomes Dynamic (a `ToDyn` row: a Dynamic-typed slot, or a type parameter erased to Dynamic at a real boundary), by
  the runtime's own `hl_make_dyn`. Generated code keeps no box cache of its own (no shared small-Int boxes). Boxes come
  from Dynamic-typed slots: `Null<Int>`, generic containers and type parameters, `Dynamic`, anonymous structures. The
  clean fix is not making the box: nullable scalars as flag and value pairs, generics specialized for scalars, which
  the IR does for every backend, so the JIT and Wasm gain as much. Tagged small Ints inside Dynamic would be a runtime
  and ABI decision for the fork, not part of this backend. Casts go through `hl_dyn_cast*` (`Null<T>` to `T` inline, as the JIT), dynamic fields through
  `hl_dyn_get*`/`hl_dyn_set*`.

  The self-compile asks for about 4.8 million scalar boxes, of which the JIT's shared Bool and small-Int boxes serve
  all but a few hundred thousand. Without a cache, an AOT compiler would allocate nearly all of them, so "no box cache"
  depends on removing their causes first, in the compiler and runtime, where JIT and Wasm gain too: the native typed
  maps box Int and Bool values on `set` (most of the requests and allocations: unboxed value slots, and `get` lowered
  to a found flag and value pair); map handles stored as values of other maps (store the handle in a reference-valued
  map); optional and default Bool and Int arguments through dispatch and overridable methods (extend the nullable
  scalar argument splitting); generics with scalar `T` (specialization); real Dynamic boundaries (JSON, `Reflect`)
  stay. Until then, generated code boxes only through the runtime's helper (`hl_make_dyn`), so the policy lives in
  one place and changes there for both backends.
- **Null and bounds checks.** A receiver gets `if (!o) hl_null_access()` unless `IrNonNullFacts` proves it non-null.
  Array accesses call `hl_array_check`/`hl_array_ensure` as the JIT does unless the IR proved the index in range
  (`IrLoopBounds`, milestone 2).
- **Null access messages.** A failed check before a field access throws the JIT's "Null access .field"
  (`hl_jit_null_field_access`); others throw "Null access", as the JIT's do.
- **Constant statics.** An `Int`, `Float` or `Bool` static stored once, with a constant, before anything can read it is
  written as that value (`CBootConstants`), so the C compiler folds what uses it: `value % M` needs no division. The
  order is Haxe's, where an initializer that reads a later static sees 0 or false, so the proof follows boot code and
  stops at the first branch, dispatched call or call through a value.
- **GC roots.** The collector scans each thread's stack conservatively, as for JIT frames and `hl2c`, so C locals need no
  registration; globals are registered by the module initialization. Stores of pointers into the heap go through
  `hl_gc_store_ref`, which records the write for incremental marking (`gc_write.h`), exactly where the JIT emits its
  barrier. A precise GC (stack maps from the IR's types) is possible later and would need shadow stacks or LLVM-style
  statepoints; it is not planned.
- **Exceptions** use the runtime's traps: `hl_trap` (setjmp) at `BeginTry`, `hl_endtrap` at `EndTry`, `hl_throw` and
  `hl_rethrow`; a trap that preserves the exception stack (`defer`, scoped cleanup) also enters and leaves an
  `hl_cleanup_trap_ctx`. Locals assigned after the `setjmp` and read in the handler are phis in SSA: in a function with a
  try they are declared `volatile`.
- **Enums** are `venum`s; payload fields are read and written at the constructor's offsets from the runtime type
  (`tenum->constructs[c].offsets`), payload-free enums in tag storage are `int` tags.

## Debug information

Each C line is preceded by `#line N "file.hx"` when its source position differs from the previous one, and every C line
after the first of one IR row repeats it (a `#line` counts the lines after it), so DWARF and PDB line tables point at Haxe
sources, and gdb, lldb, perf and sanitizers report Haxe lines. Rows of no source are line 1 of `<generated>`, as `HlLower`
places them. A function's definition is at its first row's line, so its prologue is a Haxe line too and a function of one Haxe
file has no line of the C file (a PDB lists a function's lines file by file, and Wine's DbgHelp and LLVM's PDB reader look in
the first file only). Functions keep their Haxe names in C (`hx_Point_sum`), which is what perf shows.

Haxe stack traces (`haxe.CallStack`, uncaught exceptions) are named as the JIT names them (`native/aot/hlc_stack.c`), and
show every Haxe call, those the IR inlined included (below), which the JIT's traces leave out: the
generated functions are in a section of their own (`hlc_text`), so `capture_stack` (the platform unwinder, `backtrace`)
keeps exactly the frames whose return address is in it, as the JIT keeps those in its code. `resolve_symbol` names a frame
by the function's qualified name (`hlc_qualified_names` in `image.c`, read-only data by slot, which nothing decodes at start;
the function starts are likewise sorted only when a frame is first named) and the Haxe file
and line of the call from the executable's own DWARF line table (`.debug_line`, read once, on the first resolve). The C
compiler never turns calls into jumps (`-fno-optimize-sibling-calls`): a jump leaves no record a frame could be restored
from. Whether it inlines generated functions into each other follows the build mode (`--build-mode`, on the request):

- **development** compiles with `HLC_EXACT_FRAMES`: generated functions are `noinline`, so every frame is a real one, as
  the JIT's are; the calls the IR inlined are restored from the inline table below. The parity runner compiles in this mode.
- **release** lets the C compiler inline. A return address can then lie in code inlined from other generated functions,
  and naming a stack restores their frames from the DWARF inline records (`.debug_info`: each
  `DW_TAG_inlined_subroutine` with its address ranges, abstract origin and call file and line): a physical frame becomes the chain of generated functions inlined at its call, innermost first, each named at the line
  where its caller calls it. Inlined runtime helpers (`hl.h`, `hlc_new_sized`) are not frames: the generated function around
  them is named at the line of the helper's call. Clones the C compiler makes (`.part`, `.constprop`) are named by their
  abstract origin.

  A capture happens at every throw, caught or not, and every `haxe.Exception` takes one, so it reads no DWARF: it keeps the
  return addresses, and the inline chains are restored when a stack is named (`haxe.CallStack`, an uncaught exception's
  report), through the expander the runtime names frames with (`realtime_set_frame_expander`). The first such stack inflates
  the inline records' sections and indexes the compilation units by address (one DIE each), and a unit's scopes are read the
  first time a frame lies in it. The line table is read only when a frame is named. Restoring the chains at capture made the
  first throw of each AOT-built process (the CLI's and the compile server's, which throw early and catch) inflate and index
  `.debug_info`.
- **optimized-debug** is release with full debug information: the same `-O2`, and `-g` instead of `-g1`, named locals, and
  an executable whose symbol table and DWARF are neither stripped nor compressed.

The IR's inliner leaves a small call within one source file to the C compiler in release and optimized-debug builds, and
inlines the rest itself (ADR 0026, decision 3).

**IR-inlined frames** (ADR 0026, decision 4). The code of a call the IR inlined is the caller's C, so no DWARF or PDB record
says it was a call. `image.c` records it in `hlc_inline_table`, one read-only, zlib-compressed blob in a section of its own (`hlc_inline`,
`__TEXT,__hlc_inline` in Mach-O), which `CInlineTable` describes: for each function with inlined code, rows by Haxe line,
file and C column, each naming a chain of inlined functions with the lines of their calls. The line table alone would not
do, as two copies of one helper in one function have the same file and line; so each C line of a Haxe line reached through
different calls is written as `HLC_AT(...)` (`hlc_prelude.h`, a macro that is its argument) after as many spaces as the
chain's number. All of a macro argument's code has the macro's column, in GCC and clang, inline records' call columns
included, so the line table's column (DWARF `DW_LNS_set_column`, `DW_AT_call_column`) tells the chains apart. Nothing is added
to the code that runs. The stack traces read the table when a frame is named, and the gdb and lldb scripts (`tools/debug/`)
from the executable, so a stripped release build has its frames too. A PDB has no columns, so with MSVC a line inlined twice
into one function reads as the first copy's.

The table of the compiler built ahead of time (a release build) is 1.6 MB of a 71 MB executable: 259 thousand rows and
168 thousand frames, stored as columns of variable-length numbers with the names after them (4.5 MB), which the compiler's
own DEFLATE packs (`std.compression.Deflate`). It is paged in, inflated and decoded only when a frame is first named, into
about 12 MB of heap; a program that names no stack pays nothing. `HLC_AT` adds 6 MB to 430 MB of generated C.

**Names** (ADR 0026). An object struct's fields are named after the Haxe fields in every build mode (`CSourceNames`): a
name that C, a macro of the headers or another field of the class has gets a suffix (`int_1`), and a field of the runtime's
own without a name is `f<index>`. A development build (`--build-mode=development`) also declares a C local for each Haxe
parameter and local, and `this` (as does an optimized-debug one), and assigns it wherever an SSA value of it is computed or a phi takes one; the function
still reads only its numbered values (`v12`), so the named locals change nothing it does. A release build declares none.
Limits: a local that only copies another value (`y = x`) changes where that value was computed, not at the assignment, as in
the HashLink debugger; two locals of one name in a function are `x` and `x_1`, as lexical scopes are not C blocks yet; and a
struct value kept in scalar locals has no named local.

`haxeon dev aot --development` and a project's development build ahead of time also compile without IR inlining
(`--no-inline`), and every development C build, by Ninja or by `haxeon_add_c_executable`, keeps all the C compiler's debug
information (`-g`, not `-g1`; with MSVC's command line `/Z7` without clang-cl's `-gline-tables-only`).

**Compression.** Haxeon's own formats use LZ4: the HL debug sections (`docs/internals/HLB_DEBUG_SECTIONS.md`) are written on
every development rebuild and decoded at every load, where speed matters. Platform formats use the platform's standard codec, so
standard tools keep working: an ELF executable's DWARF is compressed with zlib (`SHF_COMPRESSED`, `ELFCOMPRESS_ZLIB`), which
gdb, perf and addr2line read; a PDB stays as the linker writes it, uncompressed (DbgHelp and debuggers read no other form; a
release archive compresses it), and macOS will follow dSYM conventions when that build comes. No other codec (zstd) is
added. A release build on Linux links with `--compress-debug-sections=zlib`; the stack capture inflates the sections it reads
with its own small inflater (`native/aot/hlc_inflate.h`; an executable carries no zlib for it): the inline records' sections
when a stack's inline chains are first restored, the line table when a frame is first named, and the inline table above.

**What a release executable keeps.** The generated C is compiled with `-fvisibility=hidden`, so the dynamic symbol table
lists libhl's functions at most, and those only when a native library may look for them (see "What an executable links"). A
release build on Linux then drops the symbol table and `.debug_aranges` (`objcopy --strip-all`, keeping the other DWARF sections): traces name frames
from `image.c`'s names and read only the line tables and inline records, and gdb and addr2line find functions from the
DWARF. A development build keeps all of it, uncompressed.

**Profiling the compiler.** `scripts/analysis/profile-aot.py` profiles `out/aot/haxeon-aot` with perf: as a release build it has no
frame pointers and no symbol table, so it records DWARF call graphs and names the frames with `addr2line` from the DWARF.

Inlining by the C compiler follows the C build's mode (`haxeon_add_c_executable`'s `DEVELOPMENT`, see Building the C); a release
build keeps `-g1`. Where the C compiler has the flag (gcc), it compiles with `-fno-crossjumping`: it would otherwise
merge identical calls of different Haxe lines, throws most often, also in inlined copies of one function, into one call
of one line, losing the others' lines and inlined frames. clang merges them too and has no flag against it, so for clang the
C declares every function it calls `nomerge`, and marks the statements that call through a pointer (`HLC_NOMERGE`,
`hlc_prelude.h`).

A frame's file is the path the `#line` directive wrote, as the JIT prints the module's debug file. The C compiler's line
table keeps a path under its working directory relative to it, so `/work/Main.hx` and `Main.hx` read the same there; the
image lists the directives' paths (`hlc_source_paths`), and the line table's files are matched to them by absolute path.

Platforms:

- **Linux (ELF)**: the section is `hlc_text`, bounded by the linker's `__start_`/`__stop_` symbols; frames come from
  `backtrace`, the debug sections from `/proc/self/exe`, the load bias from `dl_iterate_phdr`.
- **Windows with MinGW (PE with DWARF)**: GCC writes DWARF into the PE image too, so the same reader serves. The generated
  functions are in `.text$hlc.2`, which the linker sorts between the markers `hlc_text_first` (`.text$hlc.1`) and
  `hlc_text_last` (`.text$hlc.3`) in `hlc_stack.c`, as it sorts every `.text$` group by name (`.` is in no C symbol, so no
  COMDAT section falls between). Frames come from `RtlCaptureStackBackTrace`, which unwinds through the SEH tables GCC writes
  for every function; the debug sections are read from the mapped executable file (their names are longer than 8 bytes,
  so they are `/N` into the COFF string table); the bias is the loaded base less the header's `ImageBase`. Paths compare with
  either separator and with drive letters. An executable links libhl statically and compiles with `HL_IMPORT=extern`
  (the fork's `hl.h` lets it be defined), so references to libhl are direct rather than through a DLL's import table, and
  its entry point is `wmain` (`-municode`), as the runtime's arguments are UTF-16 there. Checked by cross-building with
  MinGW and running the six stack programs under wine in both build modes, against the JIT on Linux.
- **Windows with MSVC** (an SDK built with MSVC, the C built with clang-cl or `cl`): MSVC writes no DWARF; its line tables and inline records are in
  the PDB the link writes beside the executable (`OUTPUT.pdb`). The section scheme is MinGW's
  (`__declspec(code_seg(".text$hlc.2"))` on each generated function's declaration and definition, the markers in
  `.text$hlc.1` and `.text$hlc.3`; link.exe and lld-link sort `.text$` groups as GNU ld does), and the frames come from
  `RtlCaptureStackBackTrace`. The link folds no identical functions (`/OPT:NOICF`) and is not incremental, so each
  generated function keeps an address of its own, with no jump thunk in place of it. Frames are named through DbgHelp
  (`HLC_STACK_PDB` in `hlc_stack.c`), under a lock, as it is single-threaded: `SymInitialize` when a stack is first expanded or named, with the
  executable's directory as the search path (the link also records the PDB's absolute path); a frame's function by
  `SymFromAddr`, mapped to a slot by `hlc_function_names`, and its file and line by `SymGetLineFromAddr64`. In a release
  build, `SymAddrIncludeInlineTrace` and `SymQueryInlineTrace` give the inline chain at a return address, whose contexts
  are consecutive from the innermost inlined function out to the function the code is in; `SymFromInlineContext` and
  `SymGetLineFromInlineContext` name each level, and each level that is a generated function is a frame, named at the line
  where it calls the level inside it, as with DWARF. A captured frame of an inlined level is its return address with the
  depth in the top byte, which no user-space address has, so an expansion allocates nothing. A capture never uses DbgHelp;
  a development build has no inline chains to expand (no inlining, so a return address is one frame) and loads it when a
  frame is first named. clang-cl may
  make a relative `#line` path absolute from its working directory, so a PDB file is matched to the longest directive path
  that ends it by component, with either separator and in any case. Without the PDB a frame is still named, from
  `image.c`'s names, with no file and line, and a release build loses its inlined frames.
- **macOS** (not implemented): no machine to test it, so it stays on the unsupported path (no frames). The design: the
  section is `__TEXT,__hlc_text` with the linker's `section$start$__TEXT$__hlc_text` and `section$end$...` symbols; frames
  from `backtrace`; the bias from `_dyld_get_image_vmaddr_slide(0)`. The DWARF is not in the executable: the linker leaves
  it in the object files (the debug map), so the build runs `dsymutil` after linking and the stack reader maps
  `OUTPUT.dSYM/Contents/Resources/DWARF/<name>`, a Mach-O file whose `__DWARF` segment holds `__debug_line`,
  `__debug_info` and the others (Mach-O section names are `__debug_*`, at most 16 bytes, so `__debug_str_offs`); the DWARF
  reader is the same once the sections are found.

Where none of these applies, `hlc_stack_init` installs a capture that returns no frames, so exceptions carry no stack. The
debugger and hot reload are JIT features and stay so.

Where the PDB is not beside the executable, DbgHelp finds no lines; whether a release ships it is decided under Shipping
the compiler.

A C file set without a table (none of its functions has inlined code) links against the empty one `hlc_stack.c` defines
weakly.

A function the C compiler inlined is a frame when its C name is a generated function's: image.c lists the generated
functions by C name with their slots (`hlc_function_names`, sorted), which needs no exported symbols or `dlsym`. The line
rows are sorted stably (several rows share an address, and the last is its line), by a merge sort of its own, as `qsort`
is not stable in every C library.

## Building the C

`--target=hlc` selects the backend as `--target=wasm32` does (`BackendTargets.parse` gives `HashLinkC`). The compile writes
the C sources into the directory `--output` names plus `.c` (`out/main.c/`), rewriting only the files whose text changed, and
does nothing more: the compiler has no C compiler driver. The C is built with CMake and Haxeon's SDK
([SDK_LAYOUT.md](SDK_LAYOUT.md), which a checkout's native build stages in `out/sdk`: the runtime headers in `include/`, the
VM library without the JIT (`libhl-aot`), the stack capture of release builds (`libhaxeon-stack`) and `libffi` in
`lib/<target>/`, the entry point and the stack capture's source, which a development build compiles, in `src/`, and the CMake
package in `cmake/`). After `find_package(Haxeon)`,

    haxeon_add_c_executable(<target> SOURCES_DIR <dir> [DEVELOPMENT])

(`cmake/sdk/HaxeonApp.cmake`) makes the executable from the C in `<dir>`: an app's release build through its runner
(`haxeon_add_app`, [PROJECT_BUILDS.md](PROJECT_BUILDS.md)), and by `tests/aot`. The C compiler
there is CMake's choice (`CC`, `-DCMAKE_C_COMPILER`, a toolchain file for MinGW), as is the parallelism and the rebuild of only
what changed; the SDK's target (`linux-x86_64-gnu`, `macos-arm64`, `windows-x86_64-msvc`, as `platform.Target` spells them)
follows from the compiler, so a compiler of the other ABI finds no libraries.

A console program's release build and `haxeon dev aot` build the same executable without CMake: `build.native.AotNinjaBuilder`
writes a `build.ninja` with the flags and libraries of `haxeon_add_c_executable` (a test holds the two to the same words), and
Ninja compiles what changed. In a checkout,

    haxeon dev aot --entry=NAME --output=PATH [--release|--development] [--exports] [--toolchain=NAME] [--root=DIR]... [sources...]

compiles a program to `PATH.c/` and builds `PATH` in `PATH.build/`; `--c-sources=DIR` builds C already written, as the native
build does for `haxeon-cli-aot` (`cli.dev.AotProgram`). Its C compiler is `--toolchain`, else `CC`, else the platform's,
and clang-cl for an SDK built with MSVC. A development build links with mold or lld on Linux where the compiler can.

Neither compiler is preferred over CMake's choice, `CC=clang` picking the other. Measured on Linux x86-64 (GCC 13, Clang 18,
2026-12-29) over the six programs of `benchmarks/cross-lang`, the geometric mean of the run times is the same: clang is
12% ahead on nbody and 6% on lru, GCC 14% on binarytrees (it inlines the recursion) and 4% on fasta and merkletrees. For
the compiler itself (`haxeon-aot`, 1535 C files) clang takes 16% less CPU to build, makes an executable 5% smaller and runs
as fast. clang needs the inline allocator marked `always_inline` (`hlc_prelude.h`): without it `nomerge` keeps the
allocator a call, which costs binarytrees 8%. `-fno-math-errno` made no difference beyond the noise.

The release flags are
`-O2 -g1 -fwrapv -fno-strict-aliasing -fno-optimize-sibling-calls -ffp-contract=off -fvisibility=hidden` with
`-std=gnu11`; `DEVELOPMENT` has `-O0`, `HLC_EXACT_FRAMES` and full debug information, `-g` (see Debug information). Haxe's `Int` wraps, and objects are read
through each other's structs; `-g1` keeps the line tables and inline records the stack traces read and leaves out the
variables and types, most of the debug information's compile time (a development build of `haxeon dev aot` has `-g`). `-ffp-contract=off` keeps each `Float` operation
rounded by itself, as the JIT does: `gnu11` would otherwise fuse a multiply and an add, across statements too, on targets
with FMA (arm64, x86-64-v3). GCC also gets `-fno-tree-slp-vectorize` and, for AArch64,
`-fno-schedule-fusion`: both of its ways of joining neighbouring fields into one load can make that load span fields that
separate stores have just written, which the processor cannot forward to it. In nbody on x86-64 (GCC 13, 2026-12-30) the
first costs 12% more cycles than without it. The second is judged from the generated code, not yet timed on AArch64. What the executable has of the VM library and of the
libraries linked into it is what it uses (see "What an executable links"). On Linux a release build
then links with `--compress-debug-sections=zlib` and drops the symbol table (`objcopy`, see Debug information); with MinGW
the entry point is `wmain` (`-municode`) and the main thread gets an 8 MB stack. A configuration with a build type other than
Release or none would add its own optimization flags; the function's come last, but MSVC's Debug checks (`/RTC1`) do not
combine with `/O2`.

With MSVC's command line (`cl`, and `clang-cl`, LLVM's compiler with MSVC's command line and ABI), the SDK is a native build
with MSVC (the `windows-msvc` preset): `libhl-aot.lib` and `libffi.lib`, built with the DLL C runtime. Each file is compiled
with `/std:c11 /O2 /Z7 /MD` (`/Od` and `/DHLC_EXACT_FRAMES` in a development build) and `/DHL_IMPORT=extern`; `/Z7` keeps the
CodeView records in each object, so parallel compiles share no PDB, and clang-cl keeps only line tables and inline sites
(`-gline-tables-only`, as `-g1`; not in a development build) and takes gcc's `-fwrapv`, `-fno-strict-aliasing`, `-fno-optimize-sibling-calls` and
`-ffp-contract=off` (`/clang:`). The link makes `OUTPUT.exe` and `OUTPUT.pdb` with `/DEBUG /INCREMENTAL:NO /OPT:REF /OPT:NOICF /STACK:8388608`
and, for a program whose native libraries look for the VM in the executable, `/WHOLEARCHIVE` of the VM library, whose objects
export its functions. The generated C needs no
GCC extension there: `hlc.h` spells the section and `noinline` as `__declspec(code_seg)` and `__declspec(noinline)`, and a
native of the VM or runtime is bound to its symbol by the linker (`#pragma comment(linker, "/alternatename:...")`) instead of
an asm label. Plain `cl` has no flag for wrapping arithmetic or for keeping sibling calls: it relies on MSVC not exploiting
signed overflow, and a release build may lose the frame of a function that ends in a tail call, which clang-cl keeps;
clang-cl is the compiler the Windows release uses.

### What an executable links

A program has only what it uses of the VM library (`libhl-aot`, about 1.8 MB) and of the static libraries of its packages.

- **The VM's and the runtime's natives.** `image.c` names the registration function of each (`hlp_NAME`, in
  `hlc_native_registrations`, by position in the native table), and `hl_module_init_aot` takes them from there instead of
  looking for them by name in the executable. The signature check is the loader's. So the linker sees every use, and drops the
  rest: `libhl-aot` is compiled with `-ffunction-sections -fdata-sections`, and the executable linked with `--gc-sections`
  (`-dead_strip` on macOS, `/OPT:REF` with MSVC; with MinGW only the archive's unused objects go). The image is never a module
  of sections, so `hl_code_read_image` does not reach the module linker either.
- **The functions of a package's static library.** The compile writes `natives.txt` beside the C (`CNativeList`): `c LIBRARY
  FUNCTION` for each C function a function of the program calls, directly or through the runtime's dispatch, or releases a
  pointer with. `build.native.NativeStaticSymbols` lists those that the archive has, and no other, in the table that
  `static_library.c` finds them in. It reads the archive's index, which GNU's `ar` and MSVC's `lib` write in one format, so
  Windows needs neither `nm` nor `dumpbin` (macOS's index is another, and is read with `nm`). `hlc_main.c` calls the generated
  `hlc_register_static_libraries` first: a call, as MSVC has no constructors in C and may drop what only an initializer refers to. `HAXEON_STATIC_SYMBOLS` keeps others that nothing in the program names (NativeKit's trace
  sink). C++ that is linked in brings libstdc++'s `std::terminate` handler with its demangler, 57 KB, also when it is
  compiled without exceptions and RTTI, as `nativekit_io` is: libstdc++'s own objects (`guard.o`, `operator new`) refer to it.
  `hlc_cxx_terminate.cpp` is one that prints the exception's mangled type.
- **When the whole VM stays.** A HashLink library (`.hdll`) finds the VM's functions by name in the executable, any of them. So
  the executable has all of `libhl-aot` and exports it when `natives.txt` says that the program loads such a library
  (`hashlink LIBRARY`) or opens libraries by names it has at run time (`open`: `std.ffi`), and when the build puts native
  libraries beside it (`EXPORTS`, which `haxeon build` and `haxeon_add_app` pass). A plain C library that the program names
  with `@library` and that is not the build's, such as the system's, does not call the VM and does not count; `haxeon dev aot`
  takes `--exports` for one that does.
- **Debugging another process.** What calls `ptrace`, Windows' debug API or Mach's exception ports (`process_debug.c`, HashLink's
  `std/debug.c` and its `mdbg`) is in no `libhl-aot` but in `libhl-debug`, which every program links after its own objects and
  never whole. So it is only in a program that uses `runtime.ProcessDebug`, whose registrations `image.c` names, also when the
  rest of the VM stays: `haxeon-aot` has it, for `haxeon debug-adapter`.

Measured on Linux x86-64 with gcc 13, release builds, in bytes: `hello-server` is the program of
`tests/integration/test-headless-server.sh`, and hello-world prints one line.

| | hello-server before | after | hello-world before | after |
|---|---:|---:|---:|---:|
| File | 4,657,184 | 1,208,304 | 2,242,072 | 401,848 |
| `.text` | 2,832,992 | 686,032 | 1,526,544 | 292,170 |
| `hlc_text` (the generated functions) | 93,555 | 93,555 | 2,354 | 2,354 |
| `.rodata` | 379,008 | 147,456 | 244,192 | 43,904 |
| `.eh_frame`, `.eh_frame_hdr` | 398,292 | 96,956 | 153,436 | 21,408 |
| `.dynsym`, `.dynstr` | 489,385 | 8,026 | 142,542 | 4,150 |
| `.rela.dyn` | 163,272 | 41,280 | 58,896 | 3,216 |
| `.debug_*` (compressed) | 83,329 | 83,813 | 17,053 | 17,001 |

Before, hello-server had 1.84 MB of `libhl-aot`, 0.92 MB of libstdc++ (iostreams and locales, for NativeKit's resource
functions, which it never calls) and 0.62 MB of `nativekit_io`. The debug information was never much: only the generated C has
any, already as line tables and inline records.

## Shipping the compiler and the CLI

The CLI (`haxeon`, the VM running `haxeon-cli.hl`) runs the compiler in three roles: one compile (`compiler.tools.CompilerMain`,
the one-shot fallback), a compile server per project (`tools.CompilerServer`, which `build.execution.CompilerClient`
starts and reuses), and the tools that carry the compiler: the language server (`editor.lsp.LspMain`, `haxeon lsp`), the typed lint rules
(`cli.LintMain`) and the FFI tools (`cli.ffi.ImportMain`, `cli.ffi.AuditMain`). Under the JIT each is a bytecode build of its own, made from
the checkout's sources with the pinned Haxe and cached (the session directory, `out/tools`), and every start of one JITs all of its
functions first (about a second for the compiler, and over a second for the CLI itself, on every command).

Built ahead of time, the CLI and the roles are one executable, `haxeon-aot` beside the VM (`HashLinkPath.directory`), whose
entry point `tools.CompilerExecutable` takes the role from its first argument (`cli ARGUMENTS`, `serve STATE`, `lsp`, `lint`,
`ffi-import`, `ffi-audit`, else the compiler's own arguments): ahead of time, code a role does not use costs nothing at start-up, and one file is what a release
ships. One executable rather than a CLI beside a compiler: the CLI's sources are the compiler's (`src`, and
the CLI imports much of the compiler), so the two are always current together and one stamp covers both; a second executable
would double the build (about two minutes) and the size for no case where one is current without the other. `build.AotCompiler`
says where it is and whether it is current, and each place that would start the CLI or the compiler on the VM asks it:

- The `haxeon` launcher (native/haxeon_main.c) runs `haxeon-aot cli ARGUMENTS` when the executable is there (by `execv`; on
  Windows as a child it waits for, with the command line as typed), and the CLI's bytecode on the VM otherwise. The launcher does
  not read the sources: the executable checks its own stamp first and, when it is stale, runs the CLI's bytecode on the VM
  instead (`hl haxeon-cli.hl ARGUMENTS`), so an edit to the CLI never runs an older CLI. Only the stamp check of a stale
  executable runs, which compares the digest of the sources as they are now with the one it was built from. To run the CLI's
  bytecode while the executable is current (to debug the CLI on the VM), remove or rename the executable.
  `--help`, `help`, `--version`, `version` and `COMMAND --help` run no compiler, so they ask less
  (`AotCompiler.informationCurrent`): only the sources whose text they print (`src/cli`, `src/project` and the server's lint
  rules) must be unchanged since the executable was published, by their times. An edit elsewhere leaves the executable stale but
  still answering them, rather than the VM compiling the CLI's bytecode to print help.
- `CompilerClient.run` starts `haxeon-aot serve STATE` instead of `hl worker.hl STATE`, under a worker version of its own
  (`compiler-session-v9:aot`), so a bytecode worker of the same sources is not reused once the executable is installed. A worker
  profiled with `haxeon build --compiler-profile-port` stays on the VM, whose diagnostics port it is.
- `CompilerClient.runOneShot` runs `haxeon-aot ARGUMENTS` instead of `hl compiler.hl ARGUMENTS`, on every platform.
- `haxeon lsp`, the typed rules of `haxeon lint` and `haxeon ffi` run `haxeon-aot lsp`, `lint`, `ffi-import` or `ffi-audit`
  (`Cli.runCompilerRole`).

The executable was `haxeon-compiler` before it held the CLI. It has a new name because the launcher cannot ask an executable which
roles it has: an older one would take `cli ARGUMENTS` for a compile's arguments, and every `haxeon` command, `haxeon dev aot`
included, would fail. The native build removes a `haxeon-compiler` left in the VM's directory.

Nothing else chooses between the two: no option, no environment variable. The executable is used while it is current, that is
built from the sources the CLI would otherwise build to bytecode. Its stamp, `haxeon-aot.sources`, holds the digest of those
sources (`CompilerSources.roots` and the standard library, by relative path and content, so it does not depend on where the files
are unpacked); when the executable or the stamp is missing, or the digest differs, the CLI and the compiler run on the VM as
before. So an edit in a checkout never runs an older CLI or compiler. A release ships no compiler sources, as its compiler cannot
change: its marker (`haxeon-release.txt`, `project.Sdk`) records the digest of the sources it was made from, and the stamps
are matched against that, so a release always runs what it ships. `haxeon doctor` says which: ok, stale or not built. A build with
a stale executable says so once, with the command that rebuilds it. Every command asks, so each file's digest comes from the
user's store of content digests (`build.execution.DigestStore`, behind every `ContentDigestCache`), kept with the file's stat
signature (device, inode, size and times) and reused while it holds: the check then reads no file, only once a file is older than
its digest by a few seconds, since timestamps are whole seconds.

A release ships the executable and its stamp for each platform in the VM's directory, so a user needs no C compiler
(docs/reference/RELEASES.md). It also ships the compiler's roles as bytecode with a stamp of its own (`haxeon-compiler.hl`, one of
the programs `AotCompiler.shipped` names, with the live development host), which `AotCompiler.program` runs on the VM when there
is no current executable, as the launcher then runs the CLI's bytecode
(`haxeon-cli.hl`): a release has no pinned Haxe to build them from its sources. The executable is made by `haxeon dev aot [--toolchain=NAME]` (`tools.dev.AotBuild`): the native build (for the hlc SDK), `--target=hlc` of
`tools.CompilerExecutable` in release mode (`ToolArtifacts.BUILD_MODE`) by the executable published before, current or
not, and by the checkout's compiler built to bytecode only when there is none or it rejects the new sources, the C built
with Ninja (`AotProgram.link`) by the C compiler given, else `CC` or the platform's, or clang-cl for an SDK built with MSVC, then
the executable (and its PDB with MSVC) published by rename (`cmake/haxeon-replace.cmake`, so a running worker, or the running
CLI, keeps its file) and the stamp written last. The C sources and Ninja's build stay in `out/aot`, so a rebuild
compiles only the C files that changed. The previous executable starts at once and needs no bytecode build of the edited
sources, so a rebuild after a one-line edit takes about 35 s instead of about 70 s; it emits the same C as the bytecode
compiler (checked file by file), as a self-hosting compiler's previous version does. The hlc build links libhl statically, so the executable needs nothing beside it; the stack
traces read its own DWARF (`-g1`), which is most of its size. On Linux the CLI with the executable builds a one-file project cold
(CLI start, compile server start, compile) in 1.2 s against 2.3 s with the bytecode worker, and a language server session starts
in 0.6 s against 2.1 s. With the CLI in it too, `haxeon --version` takes 0.13 s against 1.3 s, and the cold build of the
perf guard's small project 7.2 G instructions against 14.0 G (its check 3.3 G against 9.8 G). The `aot-compiler` suite builds it,
checks each role and runs the suites that compile through the CLI with it.

On Windows the release builds the executable with clang-cl (`haxeon dev aot`'s default for an MSVC SDK, MSVC's ABI and C runtime, as the VM is
built), and ships its PDB, `haxeon-aot.pdb`, beside it. Without the PDB a trace names each frame's function from the module
image but gives no file and line, and loses the frames of the functions the C compiler inlined, where the other platforms give
both from the DWARF their executables keep: a trace of an internal error is what a user sends back, so it is worth the size.
The PDB keeps only line tables and inline sites (clang-cl's `-gline-tables-only`): built from this tree, about 21 MB beside a
14 MB executable, 5 MB compressed in the archive. DbgHelp finds it in the executable's directory. `haxeon dev aot`
publishes it beside the executable, where the release package takes it from.

## Testing

- `tests/aot/test-aot-programs.sh` compiles each program of `expected-exits.tsv` for `hl` and for `hlc`, runs both, and
  compares exit code, stdout and stderr; `tests/aot/skips.tsv` names what it leaves out, and why. The script prints pass, fail and
  unsupported counts (a compile that stops at an unsupported IR construct is reported as such, not as a failure).
  The programs that compare every frame of a stack (`nested-call-stack`, `uncaught-inlined-stack`) compile their `hl` side
  with `--no-inline`, and `hlc` with inlining, which must show the same frames. `tests/integration/test-aot-debug-inline.sh`
  checks IR-inlined frames in the stack traces of every mode and in gdb and lldb.
  A few compiler processes compile all programs, and one build (`tests/aot/CMakeLists.txt`) makes all their executables. What a
  program does on HashLink is kept in `out/aot-reference`, by the content of all it comes from, for the runs in the other modes.
  `--aot-compiler` compiles with the compiler built ahead of time, left unpublished in `out/aot`
  (`haxeon dev aot --no-publish`): CI's release and sanitized runs take it, and the development run keeps the compiler stock Haxe built.
- The compiler itself built with `hlc`: compiling the self-compile input must give byte-identical output to the JIT
  build, and its speed is the benchmark that decides how far to go.

## Milestones

1. **Core.** The target, the session backend, the image and initialization, the C shape, and the lowering of
   constants, arithmetic and comparisons, control flow and phis, static calls, globals, objects and fields, virtual
   calls, closures, boxing and casts, arrays, strings, enums and exceptions; unsupported constructs are a clear compile
   error. The test runner and its first list of programs.
2. **Speed and coverage.** What `HlLower` writes inline: the runtime fast paths, value-array reads, typed interface
   method tables, the JIT's inline allocation; ordinary C function calls (`CNativeCall`, still unsupported); bounds
   checks dropped by loop proofs. The parity runner in the test driver.
3. **Debugging and natives.** Haxe stack traces (`#line` mapping is in milestone 1); direct native calls; perf symbol
   names.
4. **No JIT.** `hl_module_init_aot` in the fork, static call trampolines, optional static type tables; an executable
   without the JIT for platforms that forbid it.
5. **The compiler AOT.** Build the compiler with `hlc`, byte-identical self-compile output, measured against the JIT.
6. **Unboxed across calls.** Value classes and scalar-replaced values passed and returned in registers between C
   functions (several C arguments, or small structs returned by value) where the IR's scalar ABI already splits them;
   no boxing at the boundary to natives that do not need it.

### State

Milestones 1 to 5 are done. `tests/aot/test-aot-programs.sh` passes the programs of `tests/programs` with the
JIT's exact exit code, stdout and stderr, stack traces included, and the `ci` suite `aot-programs` runs it; `aot-programs-release` runs it on a release build, and `aot-programs-sanitized`
with AddressSanitizer and UndefinedBehaviorSanitizer (`--sanitize`). No IR construct of the programs is unsupported.

Milestone 2: the C lowering writes what `HlLower` writes inline, from the same decisions
(`HlLoweringDecisions`: the value array constants and read selection, `cNativeInvocation`): the array push and byte read and write
fast paths, also at calls of their shared helpers (`IrSharedRuntimeCalls` saves the JIT start-up time, which C does not pay);
value array reads from the scalar lane with the view resolved where the array value is defined; the typed interface method
table prologue of dispatch functions; ordinary C function calls (`CNativeCall`) through the runtime's dispatch. Array bounds
checks are inline compares, dropped where an earlier check in the block still holds (`IrLoopBounds.keepsArrays`) or the loop
proves the index in range (`IrLoopBounds`).
Linux release builds of native programs enable `CompileOptions.inlineAllocation` (`--inline-allocation`). At startup
`hl_jit_alloc_prepare` describes each eligible type. The VM header `gc_inline.h` defines the ordered allocation guards for JIT objects,
boxed integers and generated C. The SDK checks their count and widths once, then `hlc_new_sized` reads the live
guards at every allocation before using the thread's allocation buffer. A pending collection, instrumentation or an
exhausted buffer takes the slow path. Line pages require bitmap updates, so they use `hl_alloc_obj`, as do unknown
descriptor layouts and unsupported targets. The generated call supplies the C struct size. When it matches the
collector's block size, the C compiler can clear the payload with constant-size stores. A mismatch falls back to
`hl_alloc_obj` so padding and allocation classes stay under the collector's control. The standalone compiler
still requires the flag.

For a cast from `Dynamic` to an object, the generated C checks for an exact type match before calling `hl_dyn_castp`.
The runtime handles nulls, subclasses and failed casts. A cast from `Null<T>` to `T` reads the box inline, as the JIT's
`emit_dyn_cast` does, instead of calling `hl_dyn_casti`.

Measured on the cross-language benchmarks (`benchmarks/cross-lang`, first bench input, median of 5 interleaved runs, wall time,
machine loaded by other work at a load of about 5 to 7), JIT, milestone 1, milestone 2: binarytrees 2.40, 2.46, 2.52 s;
nbody 0.48, 0.50, 0.48 s; spectral-norm 0.41, 0.74, 0.31 s; fasta 0.90, 0.96, 0.85 s; merkletrees 0.76, 0.81, 0.86 s;
lru 0.27, 0.28, 0.28 s. The array checks are what spectral-norm and fasta gain. binarytrees and merkletrees spend most of
their time in the collector's marking threads, which the generated code does not change; inline allocation shows no gain
there. nbody and lru are within noise.

Milestone 3: Haxe stack traces as the JIT's, frame for frame (Linux; see Debug information), and direct calls of the VM's
and the runtime's natives. Keeping every frame means no inlining between generated functions and no sibling calls; on the
same benchmarks that costs nothing measurable but merkletrees (recursive small functions), about 0.88 to 0.95 s, within
this machine's noise but worth the milestone 5 measurement of inlining with DWARF inline records.

Milestone 4: the executable initializes its module with `hl_module_init_aot` and calls through generated trampolines; the
JIT is never initialized, and since this round not linked either. The SDK's `libhl.a` is `hlvm_aot` (`libhl-aot.a` in the
build): `hlvm`'s objects but for the JIT's (`jit*.c`), whose entry points the fork's `jit_none.c` gives for a VM without
it (`HL_NO_JIT_SOURCES` in `vendor/hashlink/cmake/hl-sources.cmake`): `hl_jit_alloc` returns nothing, so a bytecode module cannot be
initialized or patched, and nothing writes code. `hl_jit_null_field_access`, which compiled code of both kinds calls,
moved from `jit.c` to `module.c`. The default `hlvm` and `hl` are unchanged. PCRE's own JIT is not compiled in either
library. Measured: a hello-world executable's code goes from 1.78 MB to 1.60 MB (stripped file 1.82 MB to 1.65 MB), the
compiler's from 19.64 MB to 19.47 MB; start-up is the same (about 6 ms for hello-world; a hello-world compile by the AOT
compiler about 0.1 s either way). The library was linked whole then, with the hot reload and debugger code inert in it; see
"What an executable links" for what became of that.

Type tables as static data: done (see Static runtime data and initialization).

Release builds let the C compiler inline, with the frames restored from DWARF (see Debug information); development builds
keep exact frames, and the parity runner uses them. In release the four stack programs (throw-string, try-rethrow,
jit-stack-trace, defer-exception-stack) and `nested-call-stack` print the JIT's traces, also with `--no-inline` (where gcc
and clang inline the chains the IR's inliner left). Measured in release (median of 5 interleaved runs, load about 4 to 6),
JIT, C inlining, exact frames: binarytrees 2.42, 2.58, 2.31 s; nbody 0.48, 0.47, 0.47 s; spectral-norm 0.41, 0.31, 0.31 s;
fasta 0.90, 0.84, 0.84 s; merkletrees 0.75, 0.78, 0.79 s; lru 0.27, 0.28, 0.28 s. Inlining by the C compiler gains nothing
measurable: the IR's inliner already took the small calls. What closed merkletrees' gap (1.09 s against the JIT's 0.86 s
before, under load) was the `Null<Int>` unboxing inline, which the JIT had and the C called `hl_dyn_casti` for; its
remaining time is the collector and `hl_make_dyn`, which the JIT boxes through its shared small-Int table inline.

Milestone 5: the compiler (`compiler.tools.CompilerMain`, release) builds with `hlc` in about two minutes (517 C
files, about 100 MB with debug information, 18 MB of code), and its self-compile output is byte-identical to the JIT-built
compiler's (`ba8b4e5ea782` on this base) on the first try: the parity programs had covered what the compiler uses. Bugs
the compiler's own traces found, each with a program: frames of modules in packages named the bare file
(`package-stack-trace`), gcc merging the throws of a function it had inlined into itself (same program), and the debug
information read in full at the first throw (start-up). Measured on the frozen self-compile input (median of 3
interleaved runs, `HL_GC_MARK_SERIAL=1`, cores 0 to 5, load about 3 to 5), JIT-built against AOT-built: wall 11.84 s
against 9.26 s; peak RSS 1285 MB against 1277 MB; main-thread instructions 50.9 G against 39.5 G. A hello-world compile,
which is mostly start-up: 1.15 s against 0.13 s, peak RSS 97 MB against 67 MB (the JIT compiles every function first).
Built with exact frames (no C inlining) the AOT compiler runs the same (9.0 to 9.1 s, 39.2 G instructions, 25 MB less
RSS), and with `--inline-allocation` too (9.4 to 9.8 s, 39.3 G): neither C inlining nor inline allocation pays for the
compiler, so both stay as they are (inlining in release, as traces lose nothing; inline allocation opt-in). The AOT build
allocates about 4 MB more than the JIT's over the compile (1.936 GB against 1.932 GB): see below. This base
predates the scalar-valued maps of the fork and of `origin/main`, so the box counts here are the old ones (about 4.8
million scalar box requests in a self-compile, nearly all served by the shared Bool and small-Int boxes): the fork pin
has the new maps API, which this base does not use.

Stack traces on Windows: programs built with MinGW have the JIT's traces (see Debug information), checked by
cross-building the six stack programs and running them under wine in both build modes. Programs built with clang-cl have
them through DbgHelp, checked by cross-building from Linux (clang-cl and lld-link against an MSVC sysroot from `xwin`, the SDK
cross-built the same way) and running under wine: the eleven programs with exceptions and stacks in `tests/programs`, in both
modes, and every eighth program of the list in release mode, against the JIT; and the compiler itself, which compiles a
program under wine to the bytecode the JIT build of it writes but for the source paths. Wine's DbgHelp reads PDB line tables
and inline sites but, as LLVM's reader, takes a function's lines from its first file only, so the wine check names lines only
in functions of one Haxe file; the `aot-msvc` workflow (manual) runs the stack programs and a few others with clang-cl and cl
on Windows in both modes. macOS is designed there and takes the no-frames path until built.

Build speed. The compiler's C build took about two minutes, of which the Haxe compile is about 27 s; the C compile was
the rest, at about 630 s of processor time with a few files over 15 s each. Changes: each file declares only what it uses
(the 3 MB header of every declaration had been parsed by each of 517 files); modules over about 600 KB of C are split
into parts; files compile as many at once as there are processors, the largest first; `-g1` instead of `-g` (the line
tables and inline records are all the stack traces read; the six stack programs pass in release, with `--no-inline` and
with clang); the module image as 64-bit words. And the largest gain was outside the C: HashLink started each compile with
`fork`, which from the 2.5 GB compiler process copied its page tables and then made it fault on each page it wrote, so
the C compiles ran one to three at a time for half the build; the fork's `hl_process_run` now starts commands with
`posix_spawn` on Linux and macOS, falling back to `fork` where it cannot. Measured (16 processors, other work at a load of
about 5 to 14): a clean release build 110 s before, 64 s after (the C part from about 83 s to about 36 s, all 16 compiles
busy throughout); a build after editing one function body 26 s before and 28 s after, the Haxe compile and one C file both
times; a clean development build, now `-O0`, 40 s, whose compiler self-compiles in 15.3 s instead of 9.5 s, with the same
output. Per-function `optimize("O1")` on the largest functions was measured and gains nothing (the time is spread over a
file's functions, not one function's size), so it is not done.

Stable names (see The C shape): struct, type, global and native names were table positions, so an added class renumbered
the types and rewrote nearly every file. Measured on the compiler's C build (release, 8 C compiles at once, other work at a
load of about 12 to 18; the C time includes the link, under a second): a no-op build writes and compiles no file either
way; a one-function body edit, 1 file before and after (1.0 to 2.5 s); an added class used from one function, 598 of 649
files and 47 s of C compile before (120 s at a load of 28), 3 files after (the class's, the function's and `image.c`) and
6.8 s; removing it again, 597 files and 55 s before, 2 files and 6.3 s after. `image.c` is now that build's whole C time
(about 6 s for 14.7 MB: the function table's prototypes, the struct definitions the layout checks need, the trampolines);
splitting it would let those compile in parallel.

Where the Haxe side of a C build goes. The compiler's phases are reported for a C build as for a HashLink one
(`CompilerDriver.writeC`: the compile, writing the C, the C compiler; the C emission is the backend's publication phase).
Measured on the compiler's own sources, release, stock-built compiler on the VM (load about 6 to 8): to HashLink bytecode
19.2 s, to C 26.7 s. The same frontend, typing and IR; the C build adds the C emission, 7.1 s (lowering functions 4.1 s, each
file's declarations 1.9 s, the module image 0.8 s and its declarations 0.3 s), and the HashLink assembly before it lowers every
function to bytecode too (1.9 s), which the C backend reads only for the image's signatures; writing 105 MB of C is 0.3 s
(1.3 s when it compares against an earlier build's files), and splitting modules into files 0.1 to 0.3 s. A file's
declarations came from five `indexOf` scans for name prefixes, two of them over the file concatenated with its declarations;
one pass now reads each identifier once (`HlcNames`), a `#line` path is quoted once, and the image's words are written digit by
digit. The C is byte-identical; the emission went from 7.1 s to 5.3 s on the JIT. With the AOT-built compiler, which is what
builds a release's: the C build's compile from 17.1 s to 14.8 s, main-thread instructions 79 G to 64 G (its HashLink build of
the same sources: 10.4 s, 44 G). What is left of the difference: the C emission (3.9 s built ahead of time), and the bytecode
lowering of function bodies the C backend does not read (1.4 s), which needs `HlLower` to intern without lowering (the types,
constants and natives a body names are interned as it is lowered). The `haxeon dev aot` build of `tools.CompilerExecutable` also
paid a frontend restart (graph 8.6 s against 1.5 s) for standard library modules only typing found (`haxe.io.BytesHex`,
`haxeon.DynamicOps`); the graph now has them before typing (docs/design/FRONTEND_RESTART.md).

Per-function C emission in parallel (designed, a later track). Each function lowers into its own text and files are joined in
slot order, so the output stays deterministic; declarations are per file and independent once lowering is done. What is shared
and mutated while lowering: the `#line` paths are recorded (`linePath`), `readsValueArrays` is set, and each file's usage
record is filled; these become per-function results merged in slot order. The symbol table is no longer one of them: the
collection pass that settles the stable names (see The C shape) interns every type, global and allocation type first, so
lowering only reads it. The workers would be `compiler.core.Parallel` threads, as the C
compiles are; the limit is the collector, since emission allocates strings at a high rate, so the gain would be less than the
core count. Peak memory would not grow: the C text is all held at once already (2.1 GB peak for a C build of the compiler
against 1.3 GB for its bytecode build).

The AOT-built compiler allocates about 4 MB more than the JIT-built one over the self-compile (1.936 against 1.932 GB): 3.8 MB in
`backend-functions` and 0.4 MB in `ir-assembly`. An allocation census of both builds by type finds it: 284,000 more 16-byte
untyped blocks built ahead of time (and 17,000 fewer Int boxes), at `HlSymbolTable.internType`. There a generic map's value
(`IrTypeMap<Int>`, erased to Dynamic) is cast to `Null<Int>` by `hl_dyn_castp`, in both backends; the runtime returns the box
as it is only when it is a collector pointer (`hl_is_gc_ptr`, as a JIT box on the stack must be copied), else it allocates a
copy. The JIT's `ToDyn` allocates a fresh box inline (`emit_box_alloc`), so the cast returns it; the C backend boxes through
`hl_make_dyn`, which gives the shared small-Int boxes (`hl_static_ints`), which are not collector pointers, so each lookup of a
small Int allocates. The fix is the runtime's: `hl_dyn_castp` returning a shared static box as it returns a collector one
(they are immutable and never on a stack), which removes the copies for the JIT's static boxes too. Not done: it is a fork
change.

Next: macOS stack traces when they can be built; the static type tables; the static boxes in `hl_dyn_castp`; skipping
the bytecode lowering of bodies for `hlc`; `image.c` split so an added type recompiles in less than its 6 s; the
self-compile against `origin/main`'s map changes.
