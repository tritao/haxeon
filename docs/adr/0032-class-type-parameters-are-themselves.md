# 32. A class's or an enum's type parameters are themselves in its code

Date: 2026-12-08

## Status

Accepted. Finishes stage 2 of [GENERIC_TYPING_ONCE.md](../design/GENERIC_TYPING_ONCE.md) and closes the gap ADR 0030
decision 6 records.

## Context

A generic class's methods and field initializers become code by typing them with the class's type parameters erased to
`Dynamic` (path 7 of the design note). That typing is also the only check most of them get: a generic function, and a
method with type parameters of its own, are checked once with their parameters as themselves (`ProgramTyper.checkGeneric`),
but a method of a generic class that declares none is typed only erased. So inside `class Box<T>`:

```haxe
public function first():T {
	var text:String = items[0]; // accepted: T is Dynamic here
	items.resize(count);        // accepted: Dynamic has a natural default
	return items[0];
}
```

Both lines are wrong for `Box<Int>`. The same two lines in `function first<T>(items:Array<T>)` are errors (E1002, E1035).
Haxe types a class's type parameter as itself in its body and reports both. In Haxeon this is an accident of how code
is made, not a rule. ADR 0030 decision 6 had to say that `resize(length)` on an `Array<T>` is checked in a generic
function's body but only per specialization in a generic class's.

An enum's methods have the same hole: in `enum Opt<T>`, a method that matches `Some(v)` and assigns `v` to a `String`
compiles. An abstract's members do not: they are checked with their parameters as themselves.

The fix exists behind an option. `--elaborate-generics` types each body once with its own parameters and makes the
erased code, each specialization and each owner specialization from that typing with the elaboration pass
(`GenericElaboration`). The test driver builds every program both ways and requires the same bytes. With the option,
the probe above reports both errors. It does not cover an enum's methods, which are typed erased with or without it.

What stops the switch was measured on this commit:

- **The compiler.** A self-compile with the option reports 46 errors. 43 are in `Lambda` (`find`, `exists`, `fold`,
  `count`): "expected T, got IrFunction" and the like, the pass's known gap where a specialization's concrete iteration
  argument meets the body's own element type. The other 3, in `HxiHaxeEmitter`, follow from a failed `Lambda.find`. None
  is a misuse of `T` in the compiler's code, which stock Haxe already types with its parameters as themselves.
- **The test programs.** 30 of the driver's programs are listed in `tests/driver/elaboration-known-differences.txt`, in six
  groups: iteration arguments (10), constrained parameters whose member is reached through the bound where a
  specialization reaches it on the class (9), nested generic calls (5), owner specializations (3: a `Null<T>` argument's
  optional field, a specialized subclass of a generic base, a constrained owner's nullable struct result), constant key-path
  arguments (2) and a generic enum constructed at the owner's own parameter (1).
- **The packages and the standard library's Haxeon-only code** have not been measured with the option: the UI showcase
  does not build with it (`std.reactive.Derived`, a nested generic call). Unlike the compiler, their code was never typed
  by stock Haxe, so a misuse of `T` there is possible.

## Decision

1. **A class's type parameter is itself in the class.** In its methods, constructor and field initializers, `T` follows
   the rules a generic function's type parameter follows: it converts to `Dynamic` and from `Dynamic` only as any type
   does, it has no natural default (ADR 0030), and it unifies with a concrete type only through a constraint. The same holds
   for an enum's type parameter in its methods. An abstract's members already follow it.
2. **One typing per body, and code by elaboration.** Every generic body is typed once, with its own and its owner's
   parameters as themselves. That typing gives the body's errors and its declaration's type, and the elaboration pass
   makes all of its code from it: the erased class (path 7), each specialization (path 6) and each owner specialization
   (path 8). Typing a body again for a representation goes, and so do the check units that exist only because it did
   (`checkGeneric`, `checkAbstractMember`'s generic case, `typeSharedUnit(checkOnly)`, `TypingOutput.checkOnly`).

   A specialization made for an argument that changes how the body is typed, not only the types it types, is the
   exception: a concrete collection passed for an iteration parameter, whose loops take the collection's own form (an
   indexed loop over an array, a direct `iterator()` call on a class, a copy of a map's values), a constant key path,
   whose reads are resolved against it, and a type argument for a constrained parameter, whose members are the
   argument's own (`Value.read`, a direct call the inliner can fold) where the body reaches them through the bound
   (`Readable.read`, a checked interface cast and call). Its body is typed for its arguments
   (`GenericInstantiation.typedForArguments`, and a constrained class owner's specialization in `ProgramTyper`). Making
   those forms in the pass would mean typing each loop and member call again inside it; the pass substitutes types and
   makes the decisions the typer records for a type parameter, and nothing else. The own-parameter typing is still such a
   body's one check. A generic struct is the exception to the exception: its one body is elaborated, by its design.
3. **`--elaborate-generics` is removed, not made the default.** Once the pass is the only path there is nothing to
   choose, and the comparison build, `CompileOptions.elaborateGenerics` and the known-differences file are deleted with
   the old path.
4. **Byte-identity is the gate while both paths exist, and each difference is decided, not matched.** A group listed
   today is closed by the pass making what typing again makes, except where typing again made the worse code. There the
   pass's code is kept and the group is recorded as an accepted change in this ADR: the constrained-member group in
   particular, where the question is whether a `[constrained]` specialization calls the member on the class or through the
   bound.
5. **No grace period.** Code the switch rejects is fixed in the change that makes it; no warning first, no `Dynamic`
   escape kept for classes (the project's rule on breaking changes).

## Steps

Each step lands alone and passes the driver's elaborated comparison for every program it removes from the list.

1. **Iteration and key-path arguments** are typed for their arguments (decision 2). Done: removes 11 programs and the
   self-compile's errors. `key-path-semantics` was listed as a key-path case, but its call passes no constant key path;
   what differs there is the elaborated `writeGeneric` (a `WritableKeyPath<R, V>` written), now listed as such.
2. **Nested generic calls** (the design note's item 4). Done: the five listed programs differed in one way, a collection
   an elaborated body passes on to an iteration parameter (`Iterator<K>` in `Map<K, V>.toString`) named the callee's
   specialization in the body's own parameters. It is named as the body represents it, as the call's type arguments
   already were (`GenericInstantiation.specialize`). Lambda names no longer differ in any listed program; the naming
   contract in the design note stays as agreed with the IR lane.
3. **Constrained parameters** are typed for their arguments (decision 2). Done: removes the 9 constrained programs and
   2 listed as owner specializations, both of a constrained owner (`generic-struct-class`, `specialized-struct-map`).
   The last three were each a decision made from a type the body's representation substitutes, made for the body's own
   parameter instead (done; the list is empty):
   - `generic-nullable-substitution`: `Null<T>` at `T = Null<Item>` became `Null<Null<Item>>` in the pass, where
     resolution gives `Null<Item>`. The substitution collapses it.
   - `std-channel`: `answer.isOk()` on a `Result<T, ChannelError>` named its helper for `T`. Every generated helper is
     named and keyed by the represented type (`TypingSession.helperType`), and enum uses are discovered for it.
   - `key-path-semantics`: a key path write to a root of type `R` did not write the result back when `R` is a struct, a
     wrong program the byte comparison caught and no run had. Whether the root is a struct, and its fields, are asked of
     the represented type (`TypingSession.represented`).

   With the list empty, every program is byte-identical with and without the option, so an elaborated program behaves as
   the retyped one does without being run. The self-compile was not, which the list had no entry for: `found == null` on
   a value of type `T` folded to `false` in the own-parameter typing, as for a type that cannot be null, and the pass kept
   the fold. A comparison of a type parameter's value with null is now a parameter operation the pass makes for the
   represented type: a test where it can be null, `false` where it cannot (`generic-null-comparison`).
4. **Enum methods** go through the same path: typed once with the enum's parameters as themselves, their code elaborated
   (done).
   - Every enum method is checked once, as an abstract's member is, whether or not anything calls it. Until now one
     nothing called was never typed, and an error an instance hides (a `T` returned as a `String` in an `Opt<String>`)
     was never reported (`EnumUncalledMethodsMain`). The standard library and the packages had no such error.
   - With the option, an instance's method is elaborated from that typing; one with a constraint is typed for its
     arguments, as a constrained specialization is. An enum method's own type parameters are indexed with their
     constraints, and a call to a sibling generic method is named for the represented type arguments.
   - A specialization a checked body made first, whose check output is dropped, is merged where code typed into the
     program (a generated helper) uses it next.
5. **Measure the packages.** Build the standard library, `ui`, `platform`, `gpu`, `audio` and `animation` and their tests,
   the web examples (Wasm GC and wasm32) and the AOT programs with the option. List every error it adds and fix each site.
   This is the language change, so it is reviewed site by site, not fixed by a mechanical `cast`.

   Measured (done): the standard library and every package type-check, the tests of ui, platform, gpu, audio,
   animation, agentkit, credentials and editor pass, the 686 AOT programs pass, and the web examples build for wasm32
   and wasm-gc. One site was rejected: `sys.thread.Tls`'s Wasm `get_value():T` returned `null` for a thread that had set
   nothing. Its `value` is `Null<T>` now, as `std.thread.ThreadLocal`'s is and as its documentation said; the one caller
   that read through it unchecked was a test.
6. **The switch.** Delete the erased typing, the check units, the option and the known-differences file. ADR 0030
   decision 6 is amended: the rule holds in a generic class's body. `GENERIC_TYPING_ONCE.md` records stage 2 as done and
   becomes the pass's design note.

   Done:
   - `--elaborate-generics`, `CompileOptions.elaborateGenerics`, the driver's comparison build and the known-differences
     file are gone. The pass makes every generic class's erased methods, every owner specialization's methods, and every
     specialization of a generic function, abstract member or enum method, except where decision 2 types for arguments.
   - A generic class's instance field initializers follow decision 1 too: each is typed with the class's parameters as
     themselves and elaborated for the erased class and each owner specialization (`ProgramTyper.elaboratedInitializer`).
     `public var value:T = 0` is an error. An unannotated field's type is that typing's, so the second typing that gave
     it (`ownParameterFieldType`, the design note's path 4) is gone.
   - `BodyTyper.ownSubstitutions` filled its function's own parameters into the one empty map every owner without type
     parameters shares, so a generic module function's `T` leaked into other bodies' contexts. Elaborated bodies resolve
     a call's written type arguments in those contexts, and `make<T>()` then named another function's `T`
     (`call-type-arguments`). It makes a map of its own. An elaborated specialization records the types it represents as
     its type arguments, not its own parameters.
   - **The check units stay**, against decision 2. They are the one typing of a body no call specializes: a generic
     function, method or abstract member nothing calls, and every enum method (step 4). Without them those bodies would go
     unchecked. A called body is still typed once per representation, its own-parameter typing with the pass inside it,
     because that typing makes three choices from the representation (`TypingContext.localTypeRepresentation`): a nested
     generic call names its callee's specialization at the represented types, a lambda's name hashes them, and the
     structures it registers are the represented ones. Typing a body once and elaborating the kept typing for each
     representation needs those three made by the pass; the check units go then. That is TODO.md's "Generic code is
     typed per representation".

## Consequences

- A generic class's errors are reported where they are written, once, in its own parameters, as a generic function's
  are and as Haxe reports them. Code relying on `T` being `Dynamic` inside a class stops compiling.
- Each generic body is typed once. On generic-heavy code, the UI showcase, the dropped units and check units were the
  larger part of the 18% of typing the design note measured; the change is measured at step 6, by main-thread
  instructions and allocations on the self-compile, the showcase and the incremental perf guard, and recorded in the
  commit.
- Warm builds: a body's unit is its own-parameter typing, invalidated by the same declaration edges as now. The elaborated
  outputs it feeds are derived from it, so an edit to the body re-elaborates them and an edit elsewhere does not.
  `--check-reuse`, `--reverse-typing-order` and the edit-replay suite stay the gate.
- `IrGenerator` and the backends see the input they see today (the design note's contract with the IR lane): this ADR
  changes how the typed code is made, not its form.

## Validation

- `TestMain` checks that in a generic class's method and in a generic enum's method a `T` assigned to `String`,
  `resize(length)` on an `Array<T>`, and a `T` passed where an `Int` is expected are errors, as in a generic function. A
  `T` stored as `Dynamic` and read back with a `cast` is accepted.
- Until step 6, the driver's elaborated comparison with an empty known-differences list. After it, the driver, the
  self-compile (converging and byte-identical to its own rebuild), `--check-reuse`, the Wasm parity and package
  scripts, the UI and package `haxeon test` runs, and the incremental perf guard. At step 6 the self-compile was
  byte-identical to the previous commit's, which the comparison had already shown for the elaborated build.
