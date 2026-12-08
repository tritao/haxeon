# 33. Small structs pass by value, and a source span is one

Date: 2026-12-08

## Status

Accepted.

## Context

A `struct` field is stored inline in its owner, but a struct in a local, a parameter, a return value or an array element
keeps a boxed representation (`docs/design/STRUCTS.md`): binding one to a parameter of a call that is not inlined allocates
a box. Scalar replacement removes the box only when the value never escapes, and a call that is not inlined is an escape
(`docs/design/INLINING_AND_VALUE_TYPES.md`). So a value type pays off only where it is read in place through its owner, and
costs an allocation wherever it is passed. The UI's `ComputedStyle` work met this (records are read through their owner
there, never passed).

The compiler's `SourceSpan` is the largest case where a value type is the right shape and the rule makes it the wrong one.
A span is a file and two offsets. It is a class, so every AST node, token span and typed node holds an 8-byte pointer to a
24-byte object: 1.23 million spans in a self-compile, 28 MiB, many of them live through typing. Its subclasses carry what
little else a span can say: a bare reference, a reference's written name, the reason compiler-owned syntax was made. As a
struct held inline it would take 16 bytes in its owner and no allocation, but spans are passed as arguments at nearly every
use (141 files, 1,359 mentions), so under today's rule it would allocate more, not less.

Two ways out were considered.

- **A packed handle.** `SourceSpan` as an abstract over a 64-bit integer: file id, start and end in one register. It never
  allocates and builds with stock Haxe, but it needs a process-wide file registry that a compile server must recycle,
  limits offsets to the bits left, and solves spans only.
- **Small structs by value.** A struct up to a few machine words is passed and returned as its fields: IR splits the
  parameter into one parameter per field and the call site passes the fields; a return writes the fields to the caller.
  It solves spans and every other small value type the same way, which is what value types are for.

## Decision

1. **Small structs pass by value.** A struct whose flattened fields fit four machine words is a set of values in IR at
   call boundaries: one parameter per field, one argument per field, and a result returned through the caller's fields
   (several results on targets that have them, Wasm multi-value; a caller-owned frame slot on HashLink). Locals of such
   structs are already scalar when they do not escape; with this rule a call is no longer an escape. Larger structs and
   array elements keep today's representation.
2. **A source span is such a struct:** the file and the two offsets, held inline in its owner. What the subclasses carry
   moves to where it is known: whether a reference is bare and its written name go on the AST reference nodes that have
   them, and a generated span's reason goes on its file (a generated span's file is a view of the real file that carries
   the reason, one per file and reason). A missing span is a field that is absent, not a null object.
3. Spans keep the same declaration on stock Haxe (`#if haxeon struct #else final class #end`, as for the compiler's other
   flat records), so the stock build still works and reads the same fields.

## Consequences

- No allocation for a span anywhere, and 16 bytes less per span-holding node than pointer plus object; the parser's
  token-table, `reference` and `merge` allocations disappear.
- Every small value type gains the same: UI geometry and style records, IR scratch records, the HashLink debug
  assignments.
- The calling convention change touches IR generation of calls, closures and dynamic calls (a struct parameter seen through
  `Dynamic` is boxed at that boundary, as a struct converted to `Dynamic` is now), the HashLink and both Wasm lowerings,
  the AOT C lowering, and debug metadata for split parameters.
- Moving reference data off spans changes every reader of `isBareReference`, `referenceName` and `generatedReason` (62
  sites).

## Findings after step 2

- A scalar calling convention already exists (`IrScalarArguments`, `IrScalarClosures`, `IrResultAreaPromotion`): a direct
  call or closure call passes a value-type argument as its fields, and returns a value through a result area, when the
  callee only reads the value or forwards it to another such callee. A callee that keeps the value (stores, captures or
  converts it) stays on boxes, on purpose: when the caller already holds a box, splitting it and boxing again inside the
  callee allocates more. Step 1 extends that convention; it is not a new one.
- With step 2 done, `SourceSpan` was made a struct in a scratch build (handwritten `equals`, a placeholder span where a
  null one was passed). Its self-compile output was identical, and it allocated more, not less: 2,880 MB against
  2,839 MB (+1.4%). Parsing allocated 4 MB less, semantic analysis 7 MB more and typing 38 MB more; span boxes came to
  64 MB of allocation against 28 MB of span objects as a class.
- The boxes come from two places. The AST's nodes are a recursive enum, and a struct in an enum payload is still held in
  a box (inline payload lowering is unfinished, `docs/design/STRUCTS.md`). And the scalar-argument clones of the typer's
  entry points (`typeVariableExpression`, `typeNamedCall`, `Scope.define`, `DeclarationIndex.declare`) box their span
  again where they pass it to a callee that keeps it.
- So step 3 needs, besides step 1 for calls, struct payloads held inline in enum cases. Both are prerequisites; neither is
  started.

## Steps

1. By-value small structs in IR and on HashLink, with tests for arguments, results, closures, `Dynamic` boundaries and
   debugging of split parameters; then wasm32, Wasm GC and the C lowering.
2. Reference data onto AST reference nodes, and generated reasons onto file views, with spans still classes. Done.
3. Struct payloads inline in enum cases.
4. `SourceSpan` becomes a struct; measure the self-compile's allocation, peak and instructions.
