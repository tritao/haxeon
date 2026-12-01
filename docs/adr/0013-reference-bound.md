# 13. A bound for "a reference": `T:Reference`

Date: 2026-12-01

## Status

Accepted, and implemented.

## Context

Generic code sometimes needs its type argument to be an object with identity, and nothing can say so. The case that
asks for it is `haxeon.ui.core.Shared<T>`. It is a struct around an object a view description shares rather than owns,
such as a scroll controller, and it is `Equatable` so that a description built again around the same object equals
the last one (`ValueView`). Its `equals` compares the two values through `Dynamic`:

```haxe
struct Shared<T> implements Equatable {
	public final value:T;
	public function equals(other:Shared<T>):Bool
		return (value:Dynamic) == (other.value:Dynamic);
}
```

That is identity only for some `T`, and nothing rejects the others:

- **A class instance:** identity, as intended. Classes and interface values always compare by identity, and a class
  cannot conform to `Equatable` (STRUCTS.md).
- **A struct:** compared by value through its own equality. Two `Shared` around equal structs are equal, which is not
  what sharing means.
- **An interface value:** identity of the value, but a struct converted to an interface is boxed anew at each
  conversion. Two conversions of the same struct are two objects, so `Shared` around them is never equal, and a view
  rebuilds every frame.
- **A function, `String`, a number, an enum, an abstract:** a closure made twice from the same method is two values,
  and the rest compare by value. None of them is an object to share.

The type's own comment says `T` must be a class and records a TODO in STRUCTS.md ("No bound says 'a reference'").
Today the two uses, `Shared<ScrollController>` and `Shared<ScrollbarVisibilityController>`, are both classes, so the
gap is in what the compiler checks, not in a present bug.

## Decision

1. **`std.Reference` is an interface every class implements.** Its body is empty, and it is in the prelude. Every class
   conforms to it without declaring it: its instances have identity. As with `Equatable`, the compiler knows it by name
   (`StdlibNames`). This is Swift's `AnyObject`, which every class conforms to, which bounds a parameter to classes, and
   which a protocol inherits to admit only classes.

2. **Nothing else implements it.** A struct, enum or abstract that declares `implements Reference` is an error, as is
   one that implements an interface extending `Reference`. `String`, numbers, `Bool`, arrays, functions,
   anonymous structures and `Dynamic` are not classes and do not conform.

3. **An interface can extend it, and then only classes implement that interface.** `interface Controller extends
   Reference` says its values are always objects, so `Shared<Controller>` qualifies. An interface that does not extend
   it does not conform, because a struct may stand behind its values.

4. **`T:Reference` is an ordinary interface bound.** At an instantiation it is checked like any other bound: the
   argument is a class, an interface extending `Reference`, or a type parameter bounded by one of those. `Dynamic`
   satisfies it unchecked, as it does every other bound. Inside the body, `==` on two `T` values is identity, so it is
   written as `==` with no `Dynamic` cast.

5. **`Shared` takes the bound.** It becomes `struct Shared<T:Reference>`, and `equals` becomes `value ==
   other.value`. `Shared<SomeStruct>` or `Shared<String>` is then a compile error at the instantiation, naming the
   bound.

## Consequences

- The gap the STRUCTS.md TODO records closes. `Shared` says what it needs in its type instead of in a comment, and
  the cast through `Dynamic` goes.
- An interface whose values are always class instances can declare it. That is also what ADR 0002's class-only
  `Observable` conformance needs, which can then extend `Reference` rather than invent its own restriction.
- **Implicit conformance is new.** No other interface is implemented without being declared. It is limited to this
  one name and to classes, and it changes no layout or dispatch: nothing is added to a class's interface table, since
  the bound is checked at compile time only and `Reference` declares no members.
- **Not yet a value type.** Swift also lets `AnyObject` be the type of a value ("any class instance"). Here a class
  converts to `Reference` only as a bound: `var r:Reference = new Thing()` is a type mismatch, and neither a cast to it
  nor `is Reference` is offered. That is deferred, not ruled out: it can be added when a use asks for it, without
  changing the bound.
- **Arrays are left out** although their `==` is identity: an array also conforms to `Equatable` by its elements, so
  "a reference" would be ambiguous for it. If a need appears, it can be added without changing the rest.
- **Existing code:** the two `Shared` uses compile unchanged. Code outside the repository that instantiates `Shared`
  with a struct or interface fails to compile, which is the point. That is a breaking change to the UI package's
  public type, with no compatibility alias (the repository's rule for renames and removals).

## Alternatives considered

- **Let a struct's synthesized equality compare class fields by identity**, as C# records and Kotlin data classes do.
  `Shared` would be unneeded and no bound would be. It reverses a deliberate rule for every struct (E1025: a struct's
  value equality does not quietly depend on object identity): a struct holding a mutable model would compare equal
  while the model changed, implicitly and everywhere. Comparing by identity stays something a field says, through
  `Shared`.
- **A keyword bound, as C#'s `where T : class`.** It needs new syntax, and still has to answer the interface
  question. An interface reuses the bound machinery, and lets an interface opt in by extending it.
- **Keep comparing through `Dynamic`** and document the rule. That is today's state; it leaves a struct argument
  compiling and silently comparing by value.
- **Let every interface conform.** That is simpler, but it would accept the case that breaks: a struct boxed per
  conversion, never equal to itself, so a view rebuilds every frame.

## Implementation

1. `stdlib/std/Reference.hx` declares the interface, and `StdlibNames` names it.
2. In the typer:
   - `TypeRelations.hasIdentity` says whether a type's values are objects with identity, and a `T:Reference` bound
     holds for exactly those (and `Dynamic`); a type parameter bounded by a class satisfies it too
     (`DeclarationIndex.typeParameterSatisfies`). A failure names the argument and says that it has no identity;
   - `implements Reference` on a struct, enum or abstract is rejected, directly or through an interface extending it
     (`DeclaredConformance.rejectReference`, E1025 as for a class declaring `Equatable`).
3. `Shared` takes the bound and drops the cast. STRUCTS.md's TODO is replaced by a reference to this ADR.
4. Test programs:
   - a class, an interface extending `Reference`, and a bounded type parameter are accepted;
   - a struct, `String`, a function, an enum and a plain interface are rejected at the instantiation;
   - a struct implementing an interface that extends `Reference` is rejected;
   - all of these run on HashLink, Wasm32 and Wasm GC.
