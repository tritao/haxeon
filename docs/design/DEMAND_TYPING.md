# Demand typing (design note)

Status: proposed 2026-11-28. Chosen over raising the small-project perf baseline when the standard streams moved onto
`std.io` ([ADR 0007](../adr/0007-standard-library-layout.md) section 10).

## Problem

A build types and lowers the body of every function of every module it loads, and then prunes what the entry does not
reach ([REACHABILITY_WALK.md](REACHABILITY_WALK.md)). Loading follows imports and mentions, so a program pays for every
function of every class it names, called or not. `Sys` names its streams, its streams name `std.io` and `std.fs`, and a
program that only calls `Sys.println` types all of them.

Measured on `tests/perf/small-project` (five sources, `Sys.println`, `sys.io.File.getContent`) after the standard
streams moved: 430 functions typed and lowered; the type-aware walk reaches 84 of them at the prune point, and 65 reach
the output. Four functions in five are typed, lowered, checked and thrown away. The standard library grows by package
(ADR 0007), and each package adds to what every program types.

## Decision

A build types a library function's body when the program reaches it, not when its module is loaded.

- **The project's own sources are typed whole**, as now: every error in code its author wrote is reported, reached or
  not. `haxeon check` of a package types every source of that package, the standard library's included.
- **A library's bodies are typed on demand**: the standard library and every dependency. A body nothing reaches is not
  typed, lowered or emitted, and a type error in it is not reported to a program that does not reach it. Its own
  package's check reports it; CI checks the standard library and each first-party package whole.
- **Signatures stay eager.** Every loaded declaration's signature, fields and layout are typed as now: overload choice,
  conformance, conversions and the live layout need them. Only bodies move.

## Reached

Two steps, the first fast and the second complete.

**Before typing** (`compiler.semantic.DemandedBodies`), a walk over the canonical program, with `DependencyScanner`
recording what each body names member by member:

1. **Roots**: every function of the project's own sources (a module that is not package code, `ModuleState.packageCode`);
   the entry; `@:keep` and `@:expose` declarations; every static initializer and class `__init__`; the functions the compiler
   names (`StdlibNames.ALL`), and every function of a module of functions it names (`runtime.DynamicOps`), which lowering calls
   without the source naming them.
2. **Direct edges**: a call, a function taken as a value, a static read, by its qualified name; an unqualified name in a
   class's or module's body is also its own static or function. The owner of a static access (`File.read`) is not a use of
   the type as a value.
3. **Created types keep all their members**: a type a reached body or signature writes (an annotation, a `new`, a cast or
   type test), the type of a static field once it is read, a type used as a value. Its methods, its fields' types and
   initializers and its bases are reached, since dispatch, `toString` and reflection reach a method by name. A static
   field's type matters only once the field is read.
4. **Static extensions**: a method called on a value reaches the statics of that name its module's `using`s and the created
   types' `@:using` bring in.

**While typing** (`ProgramTyper.typeReachedBodies`), a closure over typed code: typing makes calls no source names, such
as a specialization calling its class's private static or a generated wire codec constructing its reader. After each
round of bodies and generated functions, every typed function added is walked for the declared bodies it calls, takes as a
value, or constructs (a constructed class whole), and those this build left out are typed, until none is. What the first
step misses costs a round, never a failed build; the IR verifier still rejects a call to a function nothing typed.

## Incremental builds

What the output holds is a function of the program, not of the build's history: an edit that reaches a new library
function types it; one that stops reaching a function drops it, as the prune does now. `--check-reuse` (a warm build
equals a cold one) and the warm-edit sweep must hold with demand typing on. A live module's layout keeps every declared
method as a stub ([LIVE_PRUNING.md](LIVE_PRUNING.md)), so reaching a body later fills a stub and moves no layout.

A build pays for what changed, not for the program:

- **Typed bodies are recorded.** Each module keeps the bodies a build typed since they last changed, whether the prune
  kept them or dropped them (`ModuleUnit.typedBody`). A reached body is selected only when it is not among them: one
  typed and pruned is not typed again on every build that reaches it the same way. If an edit makes typed code call it,
  the closure types it.
- **Settled bodies are not walked.** A recorded body that did not change had what it reaches typed with it, so the walk
  passes it without scanning it, and a type all of whose members are settled, in a module unchanged since, is not
  scanned either. The walk starts from what changed: the project's changed bodies and the kept library bodies that
  changed. It looks names up through the module that declares them and indexes only the modules it looks into.
- **A dropped reach is found, not assumed away.** Each scan's references are kept with the body (`ModuleSessionRecord.bodyReferences`).
  A build whose edit can have stopped the program reaching a library body walks it whole: a module left the program, a
  declaration other than a body changed, a module's static extensions or the walk's roots changed, or a changed body names
  less than its last scan found. The whole walk reaches what a fresh build's would, following a settled body's kept
  references instead of scanning it again, and scanning one only typed code reached. The prune then marks from what it
  reached along typed code (the closure's rule), a function keeping its origin and what was made for it, and drops the
  library bodies left unmarked with everything made for them, forgetting them as typed (`sweepUnreachedBodies`). Other
  builds pay for neither; `--check-reuse` walks and marks on those too and fails if anything would have been dropped.
- **The closure runs only when the build types a body.** It does not walk a specialization the build keeps, nor, while
  the declarations are kept, a generated function the last build also had: each is the same function, with the same
  callees, typed then.

## Specialization members

A generic owner's specialization (`$generic:$owner:std.collections.HashMap[layout,layout]<Int,Int>`) is a created type, but
none of its members is reached by a name its source writes: the specialization is made while typing. Instead of typing
every member of each one, a specialization of a class that nothing extends and that implements no interface, neither
extern, abstract nor `@:keep`, keeps only the members its program reaches (`SpecializationMembers`). Its constructor,
`toString` (converting any value to text can call it), its dynamic methods, its property accessors, its `@:keep` members
and the members lowering calls on every map (`IrMapLowering`) are always typed. Another member is typed when typed code
asks for it, by a note of the walk the closure uses (`ReachedBodies.reachesOf`):

- a call of the member or the member taken as a value (`Owner.member`), or a method call on an instance of the class, which
  names the method's declaration (`Class.member`);
- an operation on a map (`$map-op:copy`, `TCollectionCall`), which every map owner answers;
- a read of a field of a `Dynamic` value by its name (`$demand:field:copy`), including a call on a `Dynamic` value
  (`runtime.DynamicAccess.field` with a literal name) and a `Dynamic` value cast to a structure, for each of its fields;
- a read whose name is a value (`Reflect.field(o, name)`), a reference to a read by name, or a `Dynamic` value cast to an
  interface (`$demand:reflect`), which asks for every member. The runtime's own reflection (`runtime.DynamicAccess`) and
  `Reflect.field` read for their callers, which carry the note; the bodies of a `@:generic` class, typed only to check
  them, ask for nothing (another generic class's erased bodies run, and ask as any code does).

A program that reads fields by a computed name (a JSON codec walking `Reflect.fields`) asks for every member, and keeps
every specialization whole: the compiler itself is one.

After each round of the closure the typer reads the notes of what it typed and types the members they ask for
(`ProgramTyper.typeDemandedMembers`), until a round types none. A cold build's output is what the typer typed.

A warm build starts from the notes of the last program's units (`ProgramUnitsMark.unitNotes`), but for the units it types
again and the members of specializations, whose notes it reads as it types or keeps them. A kept specialization with a
member nothing asks for any more is completed again without it. The notes of a unit the prune then leaves out (a library
body an edit stopped reaching) can still have asked for a member, so after marking, the prune works out from the marked
units' notes which members the program asks for (`MemberDemands.dropUnasked`): one it does not ask for leaves the
specialization, its object (made again) and the specialization the session keeps, and the prune drops its function. A
member is the program's while its specialization has it (`MemberDemands.stays`), and a mark holding one its specialization
dropped marks afresh. A live build types every member: its layout keeps every declared method
([LIVE_PRUNING.md](LIVE_PRUNING.md)).

## Gates

- Self-compile byte-identical before and after: the compiler is a project whose output already equals what the walk
  reaches, so typing less must change no byte.
- The driver (plain and live), Wasm parity, the differential suite and `--check-reuse`, and a
  whole-package check of the standard library and the first-party packages.
- `scripts/perf-guard.py`: the small-project metrics return under their baseline without a raise. The self-compile
  barely moves, since the compiler reaches 93% of what it types.

## Steps

1. **Record**: count, per build, the bodies typed and the bodies the walk reaches (the report above), on the corpus, the
   self-hosting project and the app.
2. **Demand**: the walk before typing selects the library bodies; the closure while typing completes them.
3. **Check whole**: every module of the standard library and of each first-party package is typed with all its bodies, so
   a body no test reaches still has its errors reported: `package-modules` (tests/integration/test-package-modules.sh,
   which the pre-push hook runs too), through `haxeon doc`, whose modules are roots.

The small project, measured with both steps: 153 functions typed (416 before, 348 before the standard streams moved),
18.9 MB allocated while typing and lowering (35.8 MB, 27.1 MB).
