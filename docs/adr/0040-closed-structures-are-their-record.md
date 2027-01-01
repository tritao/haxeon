# 40. A closed structure is its record

Date: 2026-12-08

## Status

Accepted and implemented. Measured results and the limits found while implementing are at the end.

## Context

Since STRUCTURE_VALUES 2a, a structure value (`Structure(S)`) is whatever object it was given, as in Haxe: a `Dynamic`
value retyped to `S` keeps its identity, and a field it lacks reads as its type's default (decision 2 of 2026-11-18).
Because any value of type `S` might not be `S`'s own record, every field access tests whether the object is exactly the
record and calls a reader on a miss, and an `Array<S>` keeps dynamic storage. The cost is paid by every program,
including those that never put a foreign object into a structure:

- a loop reading two fields of `Array<{x:Int, y:Int}>` elements runs 40 instructions per iteration instead of 22;
- a self-compile runs 3.1% more main-thread instructions. It makes 77.7M structure accesses and none of them miss.

Only a few source conversions can bring a value that is not `S`'s record into `S`. Measured on the compiler's own
sources (2026-12-08, a scratch typer probe and an IR census):

- Every structure value the IR makes comes from its own record literal (2915 sites, none from another record).
- All 3974 `Dynamic → S` casts in the IR restore a value that was `S`: values stored as `Dynamic` (2824), and values
  read back out of erased generics such as map and array reads, generic returns and function adapters (1150). An IR cast
  cannot tell a restore from a real conversion; the typer can.
- At the typer, about 90 conversions in the whole compiler could open a shape. The four hottest shapes (`AstField`,
  `AstFunction`, `IrObject`, `AstClass`, 46% of the accesses) are reached only by restores written as casts:
  - `ObjectMap`'s natives return `Dynamic`;
  - `Reflect.copy` returns `Dynamic`, where Haxe declares it `copy<T>(o:Null<T>):Null<T>`, and it does copy a record
    as a record of the same type;
  - two `Dynamic` holders of IR declarations, in RuntimeAbi and IrVerifyStage.

## Decision

Exactness is decided per shape, for the whole program, by the typer.

1. A shape is **open** when the program converts into it a value that may not be its record:
   - `Dynamic` retyped to it, by an implicit conversion or an untyped `cast`;
   - a cast to it from another type (a class instance, a structure of another shape, an array or map whose elements
     would change shape);
   - `Dynamic` converted to a type parameter, inside a generic function or class that some instantiation gives the shape
     to;
   - a field (or array or map element) of an open shape, whose values come from the same source;
   - a type argument of an open type parameter, also when it reaches that parameter through other generics' type
     parameters, or when a class fixes it in what it `extends` or `implements`;
   - a function value held as `Dynamic`, which a call through it passes any value: its parameters' shapes;
   - later, width subtyping or a class instance converted to it, when those land.

   Erased generics are not openings: a value read back out of `Map<String, S>` was put in as `S`. Neither is a cast from
   `Null<S>` to `S`, nor `cast null` into a type parameter, which goes through `Dynamic` but is no shape's foreign object.
   Two kinds of code are trusted, as the compiler's own contract rather than the program's:
   - a native's declared signature: an extern that takes and returns `T` gives back what it was given, as every native's
     types are already taken on trust;
   - the `runtime` package, which implements the language's own operations (dynamic access, reflection): its conversions
     are the compiler's. `runtime.DynamicAccess.copy` copies a record as a record of the same type, so `Reflect.copy` keeps a
     closed shape closed.
2. Every other shape is **closed**: a value of type `S` is always `S`'s record. Its field accesses are plain field
   operations, with no test and no reader, and `Array<S>` has typed storage. An open shape keeps the guarded access of 2a.
3. Live builds keep every shape open, since a reload can leave objects of an older layout anywhere.
4. Open or closed is a program-wide fact of the typer, tracked by the query engine. An edit that opens a shape relowers
   its readers, as an edit that changes a field's type does. Each shape's openness is a fact of its own
   (`LoweringFacts`, keyed by the shape's name): what the IR generator makes (a unit's IR, an object, a printer, a boot
   function) reads the facts of the shapes it lowers, so a flip makes again only what read the flipped shape.
5. The standard library and the compiler do not open their hot shapes by accident. `Reflect.copy` becomes generic, as in
   Haxe (`copy<T>(o:Null<T>):Null<T>`). `ObjectMap`'s natives take and return its type parameters. The two declaration holders become typed. Openings
   in cold code (memo reads, tools) stay and keep those shapes guarded.

## Consequences

- Haxe semantics are unchanged where they are used: a `Dynamic` retype keeps identity and reads missing fields as
  defaults. Only the shapes such code touches pay for it.
- A closed structure costs what a class costs, in user programs as in the compiler, without converting typedefs to
  classes. `@:structInit` remains a compatibility feature, not a performance one.
- Extern functions gain type parameters, which Haxeon does not accept yet (`E1020`). At a call, an argument of a type
  parameter's type is passed as the native's erased type and the result converts back to the instantiated type: a
  conversion the compiler makes, not the program, so it opens nothing. `ObjectMap`'s natives use them.
- The test and reader stay in the code base for open shapes and live builds.
- A diagnostic (or a `--explain` report) can say why a shape is open, so a hot shape opened by accident is visible.
- Risk: an opening the rules miss makes a foreign object reach a plain field access, which reads the wrong slot. The
  checked builds keep the guard on closed shapes as an assertion, so a missed rule fails a test instead of reading
  garbage.

## As implemented

- Decisions 1 to 4 are as above (`ConversionResolver.recordStructureOpenings`,
  `FrontendTypingPhase.resolveOpenedStructures`, `LoweringFacts.openness`). Decision 5: `DynamicAccess.copy` is generic,
  extern functions take type parameters, the two declaration holders are typed, and `ObjectMap` is now a Haxeon class,
  generic like any other, with no natives to declare.
- A missed opening rule does not read a wrong slot: an erased value that reaches a closed shape passes a checked cast,
  which throws `Can't cast`, in every build. That is the assertion the consequences ask for, so closed shapes have no
  guard of their own.
- Not opened: a write by name through `Dynamic` (`d.field = value`, on a class instance or a record) of a foreign object
  into a field whose shape is closed. It throws `Can't cast` instead of storing the object. Opening it would open the
  structure fields of every class that is ever held as `Dynamic`.
- On the compiler's own sources, 12 shapes are open, all in cold code. `AstField`, `AstFunction`, `IrObject` and
  `AstClass` are closed.

## Measured

Against the same compiler keeping every shape open (2026-12, six alternating self-compiles on a loaded 20-core Linux
host, release bytecode on HashLink's JIT):

| | all open | closed |
|---|---|---|
| self-compiled compiler, bytes | 12,644,387 | 12,510,079 (-1.1%) |
| compiling the compiler, user CPU | 18.75 s | 18.02 s (-3.9%) |
| `Array<{x:Int, y:Int}>` loop, 102M elements | 275 ms | 48.5 ms (5.7x) |
| that program, bytes | 47,610 | 6,010 |
