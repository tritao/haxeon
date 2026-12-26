# Inlining and value types

Status: the inliner and non-escaping scalar replacement are implemented and on by default; set `--no-inline` to
turn off inlining. HashLink also constructs eligible values directly in inline fields. Later optimization stages remain
design. The inliner's incremental and hot-patch rules below are implemented and tested (`ModuleMain`,
`CompilerSessionMain`, `InlinePatchMain`), and the build tool keys its compiler worker and artifact cache on the setting.
The suite, the Wasm parity run, the differential tests and the self-hosting fixed point (`scripts/check-self-hosting.hx`)
pass in both modes. Inlined code keeps its callee's provenance, so stack traces and profiles attribute it to the caller;
use `--no-inline` when you need exact frames.

## Why

Every object is a separate GC allocation and there is no inliner, so small values cost a heap object each. Measured in
Materia's editor (`app/tests/performance`, `--scenario primitives`): a `LayoutStyle` is 288 bytes spread over five objects,
a `RenderNode` is 936 bytes, a `Text` widget build is 3.3 KB, and `ResolvedLayoutItem` decoding allocates four objects per
node. A tab switch rebuilds about 320 nodes, so the fixed per-node cost sets the total.

Marking small types `@:value` today makes this worse (`LayoutAxis` as a value class grew `LayoutStyle` from 288 to 336
bytes): the value is stored inline in its parent, but every construction still heap-allocates a temporary and copies it
in. HashLink has no stack structs, so removing those temporaries has to happen in the compiler's IR.

## Done

- `65bbd540` Instance-method calls on a value class lower to direct calls. They used to lower to `CallMethod` through a
  prototype slot; value structures have none, so the JIT asserted (`emit_opcode`).
- Null handling: value classes are stored inline, so null cannot reach one. `null` and `Null<V>` are no longer assignable
  to a value class `V` (E1002), and an instance field of type `Null<V>` is rejected (E1022). Nullable value locals,
  parameters and returns are still allowed because they are pointers. Before this, `h.v = null`, an unguarded optional
  parameter stored into a field, and a `Null<V>` field all crashed with SIGSEGV at address 0.
- Maps of value classes: on HashLink a value class is a struct with no `hl_type *` header, so it cannot sit in the map
  runtime's dynamic value slot. `set` passed the struct pointer through unboxed, and `get` then cast it back by reading a
  header it does not have (SIGSEGV at address 0). Each entry is now stored as a one-element array of the value class,
  unboxed by `get`, key-value iteration and `values`. Wasm keeps storing references directly
  (`tests/programs/value-class-map.hx`).
- Array `pop` and `shift` of value classes: the reference array runtime hands back the stored element pointer, which
  the IR generator cast back from `Dyn`, reading the same missing header (SIGSEGV at address 0, even when the result
  was discarded). The call is now typed as the element directly. `IrGenerator.isHeaderlessValueClass` is the one test
  for both cases (`tests/programs/value-class-array-pop.hx`).

## Value semantics

A value class has copy semantics on every target. Binding an instance to a new location gives that location its own
copy: a variable (`var b = a`, also with an inferred type), an argument, a return value, or a store into a field, array
element or map. Writes through a place still write in place (`h.span.start = 3`, and a method called on a place
mutates it), so a receiver is not copied. A fresh value (a `new`, a call result) is not copied again.

The typer inserts a `TCopy` node where `coerce` binds a place to a value class, including conversion to Dynamic, and
the IR generator expands it to a new object with the same field values, copying nested value classes in turn.
Immutable values need owned storage too: a packed field read can point inside its parent, and a dynamic box holding
that interior pointer does not keep the parent alive through heap marking. Copies must also preserve the old value
when the parent's inline slot is replaced. Scalar replacement and copy elision remove copies where safe. Before this, HashLink
stored value fields inline and handed out pointers into the parent while Wasm used ordinary references, so
`var alias = h.span; h.span = new Span(5, 6)` meant two different things; the parity suite now runs the same value
class programs on all three targets with no skips.

Not covered yet: the loop variable of `for (x in values)` and generic value classes. A value class must conform to
`Equatable` for fieldwise `==`; `haxeon.Equality.equals` selects the same declared equality from its static type.

## Plan

Four stages, each with a measurable checkpoint. Each stage must keep the full driver suite and Wasm parity green.

1. **Inliner v1.** Small leaf functions and value-class methods; honors `inline` on functions.
   Checkpoint: stdlib `inline` helpers (`StringBuf`, `Std` wrappers) actually inline.
2. **Scalar replacement** of non-escaping value-class instances, with a small dead-code pass.
   Checkpoint: the `Insets`/`LayoutAxis` temporaries disappear in the `primitives` benchmark and the `@:value`
   experiment flips from worse to better.
3. **Construct-in-place** for value fields and array elements, then convert `Rect`, `Point`, `Transform2D`, `Color` and
   poses to `@:value`.
4. Optional: inline frames in debug metadata.

## Where the pass goes

The IR is SSA per function (`IrFunction`: an `IrBody` of rows in blocks, value ids are function-local).
Functions are generated independently and cached per module (`ModuleUnit.ir`, and by name in the session's query
database, `SessionState.irGeneration`).
The only point where every function and the object tables coexist, before both backends, is between
`IrGenerator.assemble` (`compilation/FrontendCompilation.hx`, the call at about line 473) and
`HashLinkBackendSession.assemble`. HashLink and both Wasm backends consume the same `IrProgram`, so one pass covers all
targets. `IrProgramAssembler.assemble` already scans all functions and rewrites `Call` to `CNativeCall` in place.

**The pass must not mutate cached `IrFunction` objects.** They are shared by `ModuleState.copy()` and by transaction
snapshots, and their fields are `final`. The pass is a pure function from the pristine IR set to fresh `IrFunction`
objects for the program handed to the backend (memoized by input versions).

**What invalidates a memoized function.** The inliner's memos are a kind of the session's query database
(`IrInlineQueries.forms`, docs/design/QUERY_ENGINE.md, slice 5), kept for the version of the function's source
(`IrFunction.version`, the object's number), with the facts its inlining read (`IrStageFacts`) and the forms of the callees it
looked at; a memo holds while its source has that version and nothing it read changed. The facts are: the settings every
function depends on (entry point, profile, the inlining, load/store and strength-reduction switches); each callee's component;
whether each callee may be spliced at all, with the parameter types a call binds to; the source of a callee copy elision read;
and each *object* consulted. A caller depends on what it read of a callee, not on the callee's identity: a callee inlined again
to a form nobody splices, or that is not spliced here, does not redo its callers, and a callee inlined again to a form that
compares the same as last build's keeps that form (early cutoff), so its callers hold too. Objects are looked up
through `IrObjectTable`, which records each name asked for, and each becomes a fact whose value is the object's description
(its base, its methods, a value class's fields, its direct subclasses). Adding a class, or changing one object's methods,
therefore redoes only the functions that looked at that object. Any new read of an object by the inliner or its passes must
go through the table, or a stale function would be reused.

## Incremental and hot-patch safety (the main risk)

Confirmed by the code:

- Editing a callee body regenerates only that function (`semantic/SemanticAssembly.hx`; the invalidation worklist is
  seeded only by signature, generic-origin and purity changes). `tests/compiler/ModuleMain.hx:63-79` asserts this.
- `HlModuleAssembler` builds `changed` and the patch set from the `regenerated` names only, and `HlLower` re-lowers and
  re-verifies only those (plus functions whose instructions carry the same source path).
- The patch runtime requires identical function types but does not constrain register count or layout, so a body that
  grows because of inlining patches fine.

So a caller that inlined a callee would keep the old body after the callee is edited. Required rules:

1. Record, per caller, the callees it inlined (transitively) and the revision each callee's IR last changed at. Validate
   on every compile, as recorded reads do for typing (`WARM_REBUILD_REUSE.md`, "Typing: recorded reads").
2. Compute the patch set by post-inline IR: `changed` is every function whose `IrBodyCodec.encode` bytes differ
   from the last published entry (the same comparison `Compiler.rehydratedChanges` uses). Callers of an edited callee
   are then re-lowered, re-verified and patched.
3. Keep the original callee: stable IDs, closures (`StaticClosure`, `InstanceClosure`), virtual dispatch and other
   callers still need it.
4. Inlining a callee can make a caller newly require a runtime native, which changes the native count and forces a full
   reload (`HlModuleAssembler`). Account for this or accept it.
5. Gate the whole pass behind a compile option that is part of the compiler configuration identity, so caches never mix
   modes. Roll out enabled for non-patchable builds and Wasm first; enable for live/watch sessions once rules 1-4 have
   tests.

## Inlining policy v1

- Candidates: direct `Call` sites and `MethodCall` on a value-class receiver (final, so statically resolvable). Skip
  virtual and interface calls until there is a proof that a method is not overridden.
- Callee: non-recursive (build call-graph SCCs by scanning `Call` and closure names), within an instruction budget,
  no `BeginTry`/`Catch`, not `__`-prefixed, not `__init*` or the entry point, not referenced by native metadata or
  `IrObjectReflection`.
- `inline function` becomes a stronger hint (larger budget). The parser currently drops it for methods and functions
  (`syntax/Parser.hx:212, 538-596, 778`); `AstFunction` and `TypedFunction` need an optional flag, and
  the function's canonical signature (`CanonicalDigest`) must include it, so that a change of it moves its `Signature` fact.

### The caller's budget

The callee's budget bounds one splice; the caller's (`IrInlineBudget`) bounds their sum, so that inlining does not multiply the
size and locals of a function that calls many helpers:

- A callee no larger than the call it replaces (a getter, a setter, a constant, one operation on its arguments) is always
  inlined, also into a caller past every limit: left a call, it would make the caller larger. One that allocates or casts is
  one IR row but many instructions, so it does not count as such; nor does one that calls beside other rows (a
  default-arguments entry), which would put a longer call in every caller.
- Every other callee needs room: growth of up to half the caller's own instructions, and of 96 in any caller.
- A callee declared `inline`, a closure made in the caller, and one given a fresh object or closure that stays local are not
  held to that room (and do not consume it), as they remove more than a call. They and the rest stop at 48 calls, or once the
  caller has 3,000 instructions.
- A struct's boxing helper (`$value-interface-wrap:`) is never inlined: an interface's cast calls one for each struct that
  implements it, and each copy would take the struct apart field by field.

The budget reads the caller's body and the callees' forms alone, in row order, so a warm build decides what a cold one does, and
the inliner's memos need no fact for it. A function that is large by its own source, such as a panel's `build`, stays
large: with `--no-inline` it has the same size.

### Mechanics

Clone the callee blocks with fresh value ids (max id + 1 in the caller) and fresh block ids; substitute arguments for
callee parameters; split the caller block at the call into a head and a fresh continuation block; turn each callee
`Return v` into `Jump(continuation)` plus a phi in the continuation (a plain substitution when there is one return);
retarget the caller's successor phi inputs from the original block to the continuation. Keep `BeginTry` last in its
block. Critical edges do not need splitting here (`PhiEdges.split` handles it at lowering). `IrVerifier` re-checks
phis, dominance and types after the rewrite and is the safety net.

## Load/store forwarding

`IrLoadStoreForwarding` removes repeated field and array reads, including reloads after a store. Array facts
stay within a block. Field facts can cross a block boundary when every incoming path agrees. Calls, exception
boundaries, raw stores and unknown effects invalidate facts. A store through a possibly aliased object or array
invalidates the affected entries. Only identical IR types can be forwarded. Storing an inline value clears all
facts because earlier interior pointers may observe that copy.

`NewObject` initializes managed reference fields to null. The pass can omit an explicit null store when it finds
the allocation within the previous 16 instructions in the same block. It crosses only integer, boolean and null
constants, primitive equality checks and stores to other fields of that object. The receiver and declared field
must have known managed layouts. This preserves stores after calls that might populate a field and stores that
clear an earlier reference. Removing the store also removes its write barrier in both native backends.

Forwarding runs on each function's final form inside `IrInliner.inlinedVersion`, before memoization and the encoded-byte
publication comparison. It also runs with `--no-inline`. `--no-load-store-forwarding` disables it independently; both switches
are included in the inliner memo fingerprint, compiler-worker identity and build artifact fingerprint. Wasm backends
consume the same transformed IR.

## Exact arithmetic strength reduction

`IrStrengthReduction` runs on the same final post-inline function and rewrites an F64 `Div` only when its right operand
is a `ConstFloat` whose raw bits are a normal power of two and whose reciprocal remains normal. It inserts a fresh exact
reciprocal constant and changes the operation to `Mul`; the original constant is untouched because it may have other
uses. Zero, subnormals, infinities, NaN, non-powers of two, `2^1023`, F32 operations and constant numerators are left
unchanged. `--no-strength-reduction` disables the pass and is part of the memo and artifact keys.

## Scalar replacement

Candidate: `NewObject(v, T)` where `T` is a value class. Uses are found from the rows' operands (`IrBody.operand`), phis and
terminators included. Allowed: `FieldGet`/`FieldSet` with `v` as the object, and constructor or method calls that were inlined
first. Escapes (bail out): `v` stored into a field or array or global, returned, thrown, passed to a call that was not
inlined, used as an `InstanceClosure` receiver, `ToVirtual`, `ToDyn`, a `MakeEnum` argument, a phi input, or read in a
`BeginTry` handler (handler values must dominate the `BeginTry` block). Rewrite: one SSA value per field, forwarded
within a block and merged with phis at joins; a field read before any write takes the zero default (HashLink `New`
zero-fills). Nested value fields recurse into independently tracked leaves. Whole nested assignments snapshot their
source leaves before updating the destination, and narrow native fields retain the truncation and sign extension of
their stored representation. On HashLink, a freshly constructed nested value assigned to an inline field is also
constructed in place. Unknown or cyclic layouts, nested optional fields, escapes, and unsafe exception-handler flows
remain allocated. This keeps the optimization conservative without changing the value's representation at an ABI
boundary.

On this machine, a HashLink allocation census over 100,000 iterations of a three-level layout value reported 100,000
`@Layout` allocations (2,400,000 bytes) before nested replacement and zero allocations afterward. Both versions returned
the same result; the census brackets only the measured loop.

There is no IR-level dead-code elimination, use-def list or alias analysis today, so stage 2 brings a small DCE for
the dead loads, stores and allocations it leaves behind.

## Debug and profiling

Per-opcode provenance is flat; there is no inlined-at chain. Inlined instructions keep the callee's provenance, so the
debugger shows the callee's file and line. Two things to fix in stage 1:

- `HlLower.functionIdentity` takes the source path from the first instruction and start/end/line as min/max over all
  instructions regardless of path, so cross-file inlined code would distort a function's enclosing span. Compute it
  from the function's own locations (or carry the function span in `IrFunction`).
- `debugBindings` refer to function-local value ids and their identities collide by name. Remap the callee's values and
  namespace the identities, or drop the callee's bindings.

Stack traces and profiler samples attribute an inlined callee to its caller. That is acceptable for v1; an
`inlinedAt` provenance field and a new debug section (unknown section kinds are skipped by readers) can come later.

**Open: logical locals.** HashLink's debug info gives a local a name, a register and a position; its type is the register's.
That holds while a local is one register of its own type, and the lowering breaks it more and more: a value type split into
lanes over several registers, an enum lowered to its tag, a nullable unboxed into a flag and a value, an erased generic, a
structure that is `dyn` (STRUCTURE_VALUES.md, slice 2a). The design: one debug section, "logical locals", made from the IR
debug bindings, that gives each source binding its logical type and how to rebuild it from registers (these registers are its
fields, this one its tag), as DWARF location expressions do; the AOT backend's DWARF would read the same data. It waits for a
debugger that reads it, and is designed with that debugger: a section no tool reads is format to keep for nothing.

## Determinism

Output must be independent of host and history (commit `634823b6`; self-hosting byte-identity in ROADMAP). Never let
`Map` iteration order affect candidate order or fresh numbering; sort names first. Decisions must be a pure function of
IR content so an incremental build equals a clean build. The checked-in bootstrap compiler needs refreshing when output
changes.

## Tests

Differential: run every manifest program with the pass on and off and require the same exit code (HashLink and both
Wasm targets); use `IrInterpreter` as a reference executor for pass unit tests. Incremental: edit a callee body and
assert every inlining caller appears in the patch and executes the new behaviour (`tests/compiler/ModuleMain.hx`
style, plus a hot-reload test). Add cases for callees with multiple returns, loops, phi-carrying successors, calls
inside `try`, and value classes stored to fields.

## Open questions

- Where the gate lives (compile option vs build profile) and how the live/watch session turns it on safely.
- Whether devirtualizing classes with no overrides is worth an IR-level override scan after value classes work.
- Whether the persisted function cache should store pre- or post-inline IR (post-inline changes what
  `rehydratedChanges` compares).
