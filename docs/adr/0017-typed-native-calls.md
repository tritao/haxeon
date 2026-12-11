# 17. Native calls are typed and direct on every backend

Date: 2026-12-03

## Status

Accepted. Steps 1, 2, 9a and 10 are implemented, and steps 5 and 9b on the VM and HL/C; decisions 9 and 10, and their steps,
were added once the idle host loop was measured. It refines [ADR 0004](0004-runtime-library-and-backends.md) and [ADR 0008](0008-native-layers.md) in how a
Haxeon program reaches native code, and its last step builds on structure values
([STRUCTURE_VALUES.md](../design/STRUCTURE_VALUES.md)). The fork change in decision 3 follows ADR 0008's rule for the VM:
kept small, not sent upstream.

## Context

A binding is an `.hxi` interface. `src/compiler/ffi/` validates it (`HxiValidator.hx`), lays out its types for the target
(`HxiAbi.hx`, `NativeLayout.hx`, and `ClangRecordLayouts.hx` for layouts clang reports), and generates the Haxe
projection a program imports (`HxiHaxeEmitter.hx`). Each `extern fn` becomes an `IrCNative` with a library, a symbol and
a signature string. What a backend then does with a call differs:

- **HashLink (the VM).** `lowerCNativeCall` in `src/compiler/backend/hl/lower/HlLower.hx` (line 2033) loads the library, symbol
  and signature as three strings, boxes every argument with `ToDyn`, and calls a runtime native named by shape and
  argument count: `__c_native_invoke_N`, or the pointer, bytes, aggregate and UTF-8 families (`discoverCDispatchNatives`,
  line 336; `cNativeInvocation` in `src/compiler/backend/hl/lower/HlLoweringDecisions.hx`, line 315). The result comes back as a
  boxed `Dynamic` and is cast.
- **HL/C.** `lowerCNativeCall` in `src/compiler/backend/c/HlcFunctionLower.hx` (line 996) emits the same call in C: `USTR`
  string literals, `hl_make_dyn` for each argument, the same invoker.
- **The runtime.** `native/runtime/native_call.c` (1,726 lines) is the other end: it parses the signature string,
  resolves the symbol, builds a libffi call, and boxes the result with `hl_alloc_dynamic` (lines 1176 to 1192).
  A callback is a libffi closure made at run time (`native_callback_create`, line 918). libffi is a pinned static build
  under `.tools/libffi-static`, linked into the runtime and the VM (`CMakeLists.txt`, lines 134 to 209).
- **Wasm.** `addCNativeImports` in `src/compiler/backend/wasm/WasmModuleSupport.hx` (line 124) declares each native as a
  typed import and the call is a `call` of it; `WasmCAbi.hx` lowers by-value records as clang does for Wasm32.

So the two HashLink backends interpret at run time a signature the compiler already knew, and Wasm does not.

What that costs:

- **Every call allocates.** A call with no arguments (`nk_time_seconds() -> f64`, `nk_time_now_ns() -> u64`) allocates
  about 41 bytes: three byte blocks and the boxed result. `PlatformClock.now()`
  (`packages/platform/src/haxeon/platform/PlatformClock.hx`) is read in `UiContext.submitFrame`
  (`packages/ui/src/haxeon/ui/core/UiContext.hx`, line 567), so an unchanged UI frame allocates 8 objects where
  [ADR 0011](0011-frames-cost-what-changed.md) wants none. `packages/ui/tests/src/FrameAllocationTests.hx`
  checks that an idle frame allocates zero bytes and that a frame changing one row stays under a byte budget whatever
  the page size; its idle check fails for this reason alone.
- **Every call is slow.** A symbol lookup, a signature parse or cache probe, a box per argument and a libffi call stand
  in for what is one `call` instruction. The UI and the renderer make many native calls a frame.
- **The compiler cannot see through it.** Conversions (UTF-8, bytes, owned pointers) happen in C behind the dispatcher,
  keyed by strings, where no pass can remove or hoist them.
- **The generality is unused.** The VM already calls its own natives with the C calling convention, but resolves them
  only through `hlp_<name>` registration functions (`vendor/hashlink/src/module.c`, `hl_module_init_natives`, lines 1174
  to 1215), which an ordinary C library does not export. And every binding in the repository is our own library: 714
  `extern fn` in the `.hxi` files under `packages/` (platform 273 with net 11 and Vulkan 4, audio 201, GPU 125, UI 71,
  animation 40, credentials 4).

The audit is small. Of those 714 functions, 13 pass a record by value, of three types (`nk_audio_vec3`, `nkui_color`,
`nkui_text_position`), and none returns one. 55 take or return UTF-8, 52 return an owned pointer or handle, and three
take a callback, of four callback types. There are no unions.

## Decision

### 1. One typed native-call model on every backend

A native call is a direct call of a function whose C signature the compiler knows, on the VM, HL/C, the C AOT backend
and Wasm alike. There is no libffi, no signature string at run time, no boxing and no dispatcher.

The dispatcher is not kept as a fallback. Until step 7 it serves only the shapes not yet moved; each step deletes the
invoker family it replaces, with no setting that chooses the old path. A signature the rule does not accept is a compile
error, not a slower call.

**Indirect calls.** A function whose signature is known when compiling but whose address arrives at run time (a loader
such as `vkGetInstanceProcAddr`, a plugin entry point found by symbol, a C++ vtable slot) is a typed call through a
pointer: on HL/C and the C AOT backend the pointer cast to the function type and called; on Wasm a `call_indirect` of a
typed table entry; on the VM the pointer wrapped as a closure of the function's HL type and called as any typed closure,
since the JIT calls natives with the C convention. That last point is checked on x64 and arm64 in step 2; if it fails,
the VM calls through a generated shim taking the pointer as its first argument.

**Calls whose signature is known only at run time** (a REPL or script calling an arbitrary C function, code inspecting a
C library as it runs) are not supported. Nothing in the repository makes one, and it could only work on the VM: HL/C and
AOT have no JIT, and Wasm calls only what it imports. If a real need appears, such as an interactive notebook binding
system libraries live, it is built then as VM-only development tooling, with the HashLink JIT generating the call from
the signature, as it already does for natives; not with libffi, and not as part of the call model.

### 2. A direct-callable rule for exported native functions

`HxiValidator` enforces what an `extern fn` may take and return, as a compile error:

- scalars: integers of every width, `i64`, `f32`, `f64`, `bool`;
- pointers and opaque handles;
- bytes and UTF-8 as a pointer and a length;
- an out-pointer where C would return an aggregate;
- a callback as a function pointer and a `user_data` pointer.

It rejects bit-fields, unions, packed records, `long double` and variadic functions, in a signature or in a record a
signature reaches. (`CHeaderImporter.hx` already refuses a variadic function on import; the rule moves the check to the
interface, where a hand-written `.hxi` meets it too.) By-value records are outside the rule until decision 7.

### 3. Every call compiles to a typed direct call

- **VM.** The native is an entry of the module's native table with its real HL type, and the bytecode marks it as plain
  C. `hl_module_init_natives` resolves a marked entry by its plain symbol in its library and skips the `hlp_`
  registration and the signature comparison; the JIT calls it as it calls any native. That is the whole fork change.
- **HL/C and the C AOT backend.** A direct call of the prototype. `CHeaderEmitter.hx` already writes prototypes for the
  typed HashLink natives; it writes them for plain C natives too.
- **Wasm.** Typed imports, as today.
- **Blocking mode.** A call on the VM or HL/C runs in the GC's blocking mode, as the dispatch's did, since C code may wait on a
  thread that needs a collection. A function declared `@nonBlocking` returns promptly without waiting on another thread, and its calls
  leave blocking mode out. Blocking is the default because a missing `@nonBlocking` costs two runtime calls, while a wrong one can
  stall other threads' collections.

### 4. Conversions live in the generated projection

What the dispatcher did around a call moves into the Haxe that `HxiHaxeEmitter` generates around the direct call: a
string to UTF-8 and back, a bytes view to a pointer and a length, an owned pointer wrapped with its release function, a
record copied to or from memory. It is typed code the optimiser sees, the same on every backend, and a function that
needs none of it (a clock read) is the call and nothing else.

### 5. Callbacks: a generated entry function per callback type, called by C directly

For each callback type, the projection generates one Haxe entry function whose parameters are the callback's C
parameters. Native code calls it as an ordinary C function; `user_data` carries the closure's id in a typed table the
projection keeps for that callback type, and the entry looks the closure up and calls it. Nothing is generated at run
time, nothing is boxed, and no C is compiled for it:

- **HL/C and the C AOT backend.** The entry is a C function already; its address is the function pointer.
- **Wasm.** The entry is a function-table entry, which C calls with `call_indirect`.
- **VM.** The JIT's convention for a function's register arguments is the C one, and its stack arguments take one
  eight-byte slot each, as the System V, Windows x64 and Linux AArch64 ABIs pass them; that is what the `c2hl` stub
  relies on to enter Haxe from C. So the entry's code pointer is called directly. Apple AArch64 packs stack arguments by
  size, so there a callback type is accepted only when its arguments fit in registers. Narrow integer arguments are
  read by their low bits, whatever C leaves above them.

The entry is where the boundary is kept: it checks that native code calls on the thread that registered the closure,
leaves the collector's blocking mode for the call and re-enters it after, and records an exception for `errorKind` and
`takeError` instead of letting it unwind through native frames.

**The rule.** A callback type Haxe makes closures for has exactly one `nullable<ptr<void>>` parameter, its `user_data`,
and a function taking it has exactly one such parameter, which the callback gets back. In the projection both
disappear: a closure captures what it needs, and the projection passes the entry and the id. A callback type without
one (`nk_task_step_fn`, which must be native code) is only called from Haxe, as a typed call through a pointer
(decision 1).

**Considered and not chosen.** A trampoline written in C per callback type, compiled with the bound library and entering
Haxe through `c2hl`: it adds generated C and an indirection on every backend, the production ones included, to work around
what only the VM's JIT lacks, and a library would need a C compiler to bind callbacks. A C entry emitted by the JIT for
marked functions: not needed, since the convention already matches.

### 6. C++ and C outside the rule get generated shims

C++ (virtual calls, constructors, destructors: `NativeDispatch` in `NativeCallPlan.hx`) and third-party C that breaks
the rule are reached through generated `extern "C"` functions that follow it, compiled by the package's native build.
`CxxThunkGenerator.hx` is the precedent and becomes the only path.

Accepted trade-off: binding an arbitrary C library with no C compiler at hand is no longer supported. Nothing in the
repository does it.

### 7. By-value records come later, on structure values, with clang as the authority

A record crosses by value once Haxeon has structure values: flat value structs whose layout is C's. How a signature
with records is lowered on a target is asked of clang (which parts are coerced to which scalars, what goes through a
hidden result pointer, what is passed as a pointer to a copy) and stored in `HxiAbi` beside the layouts. No table of
calling conventions is written by hand. What clang will answer, in brief:

| Target | Records by value |
|---|---|
| x86-64 System V | classified in eight-byte units as integer or SSE; up to 16 bytes in registers, larger on the stack; results in up to two registers, else through a hidden pointer |
| Windows x64 | 1, 2, 4 or 8 bytes in one register; anything else as a pointer to a copy |
| AArch64 | up to four floats of one type (an HFA) in vector registers; up to 16 bytes in general registers; larger as a pointer to a copy; Apple's variant differs in stack packing and alignment |
| Wasm32 | clang's basic C ABI: a record of one scalar as that scalar, any other as a pointer |

- **C backends** get it free: the C compiler lowers the call.
- **Wasm** follows clang's lowering, as `WasmCAbi.hx` does today (`tests/ffi/wasm32_value_records.hxi`).
- **VM.** A signature whose records clang lowers to scalar parts becomes a call with those scalars. The rest
  (results in two registers, System V records on the stack, an AArch64 HFA when the vector registers run out) go through
  a generated shim that takes pointers, for the VM only. The JIT learns a case only if a profile shows the copy
  matters.
- **Callbacks** with by-value records use the same lowering.

Until then NativeKit uses pointers and out-pointers. Its small geometry types (`Rect`, `Color`, `Vec2`) switch to
by-value once this lands.

### 8. An ABI conformance matrix

A generated C test library has one record per case (integers only, floats only, mixed, an HFA, an odd size such as 3
bytes, more than 16 bytes, nested, with arrays), each as an argument, a result and a callback argument. It runs on Linux
x64, Windows x64, macOS arm64, Linux arm64 under qemu, and Wasm. Beside it: every scalar call shape allocates zero
bytes per call, and the frame-allocations idle check is exactly zero.

### 9. Outputs come back as values

A function with out or in-out parameters makes no managed object per call, and keeps the shape of a function returning
its outputs.

Today the projection allocates for a call with outputs:
- a 4- or 8-byte scratch buffer per scalar output (two objects each);
- a result object holding the status and the outputs (`Nk_poll_eventOutResult`);
- and, in the `_checked` variant, an anonymous object copied from it.

The event pump polls about four times a frame, so this alone is most of what an idle loop allocates once the calls are
direct.

Instead:
- **The result is a value.** `<Function>OutResult` is a `struct`. A struct returned from a function comes back in the
  caller's slots (the scalar-result convention of value types: references to caller registers on HashLink, multiple
  results on Wasm), so returning it allocates nothing. The `_checked` variant with several outputs returns the same
  value instead of copying it into an anonymous object.
- **Scalar outputs are written into the caller's frame.** The wrapper passes C a pointer to its own local for each
  scalar output: on HashLink eight bytes in its own frame (`RawPtr.frameBytes`, made as a call's result area is), a
  slot on the shadow stack on wasm32. Wasm GC is
  single-threaded and has no linear memory for the program's values; there the outputs go through one scratch area the
  module keeps.
- **Call sites do not change.** `var size = nk_surface_get_framebuffer_size(surface)` reads its fields as before.

Not chosen: outputs into an object the caller keeps and passes in (`f(args, out)`). It makes every caller write by hand
what the compiler does for value returns, changes every call site, and would be undone once values come back without
allocating.

### 10. A structure pays for managed roots only when it holds a managed pointer

A structure whose fields include a pointer can carry managed storage that native code reads through that pointer, such as
a bytes view, a UTF-8 copy, or a nested array. That storage must stay alive as long as the structure. Today every such
structure gets a roots array at construction, whether or not Haxe ever stores a pointer in it. The array is:
- sized from the structure's byte size rather than its pointer fields;
- built one `push` at a time;
- attached through a second bytes object that views the first.

Most of these structures are filled by native code (an event, a frame target), whose pointers are native-owned and need
no root.

Instead:
- **Construction allocates the storage only.** On HashLink and Wasm GC the bytes object has the slot for roots; on
  wasm32 plain bytes keep their data inline and have none, so a pointer-bearing structure's storage is a view of its
  bytes, as before, but without roots.
- **The table is made on first use.** The first Haxe store of a managed pointer makes it: one allocation, with a slot
  per pointer-sized offset as before. The runtime stores into it (UTF-8 fields on Wasm), so generated code makes it
  before such a call; readers accept a structure without one.
- **Copies carry the table along.** Copying a structure (`arrayOf`, a nested getter or setter) copies root slots only
  when the source has a table, or clears them when only the target has one. A nested structure read from a field gets
  its own table, never its parent's.

## Steps

Each step stands alone and leaves every suite passing.

1. **The rule, as a report.** `HxiValidator` implements decision 2 and reports each NativeKit function that breaks it,
   without failing the build. Validated by validator tests for each accepted and rejected shape, and by the report
   matching the audit above.
2. **Direct calls for functions that already follow the rule.** The plain-symbol resolution in `module.c`, and
   `HlLower` and `HlcFunctionLower` emitting a direct call for a function whose arguments and result are scalars,
   pointers or handles, and typed calls through a pointer (decision 1, indirect calls); the rest keep the dispatcher
   until their step. This fixes the idle frame. Validated by
   `packages/ui/tests/src/FrameAllocationTests.hx` landing with it and passing, a zero-allocation test per scalar shape, and the
   FFI suites on the VM and HL/C.
3. **Conversions into the projection.** UTF-8, bytes views, owned pointers and record copies are generated Haxe around a
   direct call, and the pointer, bytes, aggregate and UTF-8 invoker families lose their callers. Validated by the FFI
   suites on every backend and by NativeKit's package tests, with Wasm parity since the projection is shared.
4. **NativeKit follows the rule.** The functions the report names are changed in C (the 13 by-value arguments become
   pointers), and the rule becomes an error. Validated by the report being empty and the package suites.
5. **Callback entry functions.** Decision 5 for callback types with a `user_data`, on the VM and HL/C first, then Wasm moves
   from host-made table entries to the same entry functions. Callback types outside the rule keep the libffi path until
   step 7, when they must follow it. Validated by a test calling an entry with garbage above its narrow arguments and a
   collection inside it, the callback tests (`tests/ffi/wasm-callbacks.hx` and its native counterparts) on x64 and
   AArch64 (under qemu), the platform frame-callback suites, and a lower budget in `nativekit_ui_host_idle`.
6. **C++ and third-party C through shims.** Every C++ call goes through a generated `extern "C"` function; the virtual,
   constructor and destructor dispatch kinds stop reaching a backend. Validated by the `tests/ffi/cxx_*` fixtures.
7. **Delete libffi and the dispatcher.** What goes: the `.tools/libffi-static` builds and their CMake wiring; in
   `native/runtime/native_call.c` the signature parser, the `native_*_invoke_N` families, `native_resolve`,
   `native_call` and the closure-based callbacks, leaving the native pointer and record accessors; in the compiler
   `discoverCDispatchNatives`, `cNativeInvocation` and the signature string on `IrCNative`. Validated by a build with
   no libffi on every CI platform and the full FFI and package suites.
8. **By-value records on structure values.** Decisions 7 and 8, when structure values can hold a C layout. Validated by
   the conformance matrix on all five targets.
9. **Outputs come back as values.** Decision 9 in `HxiHaxeEmitter`, in two parts that do not depend on steps 3 to 8
   and come next. 9a: the result is a `struct`, and the checked variant returns it. 9b: scalar outputs written into the
   caller's frame, which needs a way for the generated wrapper to take a local's address and its lowering on each
   target. Validated by a zero-allocation test per output shape (scalar, handle, structure, mixed), the FFI and package
   suites with Wasm parity, and a lower budget in `nativekit_ui_host_idle`.
10. **Roots on demand.** Decision 10 in `HxiHaxeEmitter`, `native/runtime/bytes.c` and the two Wasm runtimes. Validated by the
    FFI structure tests (pointer fields set from Haxe and from C, nested and array fields, copies), the GC stress
    run of the package suites, and a zero-allocation test for constructing a pointer-bearing structure that native
    code fills.

## Consequences

- **Speed.** A native call costs a call: no allocation, no lookup, no boxing. Every native call gets cheaper, and the
  UI and renderer make many a frame. An idle frame allocates nothing again.
- **A smaller runtime.** libffi and most of `native_call.c` go, with their per-platform builds (two MSVC
  configurations on Windows). The VM needs no executable memory for callbacks.
- **A lost feature.** A library cannot be bound from its header alone at run time; a binding outside the rule needs a C
  compiler for its shim. Packages with native code already have one.
- **An audit.** The 714 functions are checked once by the validator; 13 change. Third-party bindings written later meet
  the rule as a compile error, with a shim as the way through.
- **A fork diff.** One branch in `hl_module_init_natives` and one flag in the native table's encoding, which the
  bytecode writer and reader must agree on.
- **Risk.** A calling-convention mistake shows as a corrupted value, not a crash, which is why by-value records wait
  for the matrix. The case to watch among scalars is a narrow or unsigned result on x86-64: the upper bits of the
  register are unspecified, and the dispatcher extended them where a direct call must do so in generated code. The
  zero-allocation tests cover each scalar shape's value as well as its cost.
- **Structure values.** Step 8 depends on that track and gives it a second user: a layout that must equal C's, checked
  against clang.
- **Output results are values.** They are copied, not shared, like any struct; nothing in the packages kept one to
  share it.
- **The AOT backend.** A native call in generated C is a C call, so the C compiler can inline a shim or a static
  library's function, and an AOT program links no dispatcher at all.
