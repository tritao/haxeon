# 35. Small structs pass by value, and a source span is one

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

## Amendment: a value stored whole into a field is read, not kept

### Context

The scalar convention's rule that a callee which keeps a value stays on boxes counted every `FieldSet` of the argument as
keeping it (`IrScalarArguments.fieldOnly`). A constructor that stores its struct argument, `this.style = style`, is the
common case of that, and a struct field is inline: the store copies the argument's slots into the owner, and nothing holds
the argument afterwards. So every constructor of the UI's views and render nodes took its style as a box, and the boxes
followed from it:

- An optional struct argument of such a callee reached it through a component wrapper (`$optional-components:T`) that the
  caller allocated at every call, even when the argument was left out (`IrOptionalScalarFlow.emitCall`).
- A value argument (a view such as `Text`) passed to a callee that keeps its style was boxed at each call.

On the UI's frame allocation test (one row of a page changed), those were about a fifth of what a frame allocated.

### Decision

1. A `FieldSet` that stores the argument whole into a field of another object counts as reading it when the field's declared
   type is the argument's value class, looked up through the owner's bases: the field is inline, so the store is a copy of
   the argument's slots. One predicate answers this for the choice and for the clone's scalar replacement, which writes the
   slots into the field (`IrScalarReplacement.parentSlotTypeIsInline`, which now walks bases too). A store into a field of a
   different type (`Null<T>`, `Dynamic`, an interface) still keeps the value, as does a store into the argument or into one
   of its own fields.
2. `keepsValue` stays the guard: a clone that cannot write the slots in place (a store the single-block rule for
   handlers excludes) still makes the argument as an object, and the candidate is dropped as before.
   The choice reads every object's field types and bases already (its walk tables compare each object's shape); a clone
   records, for each store of a value into a field, whether that field holds it inline (`INLINE_FIELD`).
3. No size rule is added for this. Clones of functions taking a whole style already split it into its slots, and the cost of
   passing slots is the same whichever way the callee uses them.
4. A join of the argument with a default made in the callee (`style == null ? LayoutStyle() : style`, `style ?? T()`) is
   split into one join per field when no access to either value can run after the edge into the join
   (`IrValuePhiScalarization.isolated`): where the destination of the edge leads, handlers included, without passing the
   value's allocation. That is what makes a copy at the edge the same as sharing the value, and it is asked of references to
   the value's inline fields too. The rule before it, that each access be in a block that dominates the edge, was both too
   strict and too weak. A copy of a nullable struct field writes the value on each side of a branch, neither of which
   dominates, so no style could be split once it had one (`grid`); and a dominating block in a loop can run again after the
   edge.
5. A value allocated in a loop's header gets no join of its fields in that block: the allocation starts each field from zero,
   where the join gave a field not yet written the last turn's value. `IrEscapeSroa` had this rule; `IrScalarReplacement` now
   does.

### Consequences

- The UI's frame allocation test measures 9,864 bytes a frame against 12,664; the optional-argument wrappers and the view
  boxes are gone from its census.
- Every package gains the same in constructors and setters that store a struct argument, and struct methods that store an
  argument into their own field become receiver-preserving candidates. On Wasm a function whose result is a value keeps its
  boxes (the Wasm scalar ABI passes arguments only), so a setter returning its argument gains only on HashLink.
- More functions become candidates, so more clones: the change has to hold on every scalar ABI target (HashLink, wasm32,
  Wasm GC, C), through the reuse checks, and in the edit replay guards, which compare warm builds with fresh ones.

### Steps

1. The `FieldSet` rule, with a program fixture (`scalar-argument-field-stores`): stores into the class's own field and a
   base's, under a branch, inside `try`, beside reads of the argument, into two fields, of an optional argument left out
   and given, a struct method storing into its receiver, and a caller changing its copy after the call, with the allocation
   checked as nothing on HashLink; a warm edit of the owner's field type and base (`ScalarArgumentsWarmEditMain`); the
   program suite with `--check-reuse`, Wasm parity, the UI suite and its frame budget.
2. Joins of an argument with a fresh default in a clone (decisions 4 and 5), with a program fixture (`struct-joins`), which
   also writes the values joined after the join, across loops and in handlers, and the passes' own cases as IR text
   (`tests/ir/value-phi-scalarization`, `tests/ir/scalar-replacement/loop-header.ir`). The UI's frame measures 7,136 bytes.
   Left of it: a style passed from a field into a callee that reads it through calls (`Text.makeNodeOf`).
3. Measure again, and decide from the census whether the style records need the UI change (grouped, shared immutable
   records) or the remaining cost is the nodes themselves.
