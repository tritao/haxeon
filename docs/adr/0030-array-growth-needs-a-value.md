# 30. Growing an array needs a value for the new elements

Date: 2026-12-07

## Status

Accepted.

## Context

`values.resize(length)` shortened an array, or lengthened it with "default values" (`std.builtin.ArrayMethods`). The default
was whatever the runtime's zeroed storage reads as: 0 for numbers, false for a `Bool`, null for everything else. For half
the element types that is not a value of the type:

- an `Array<String>` or an `Array<Foo>` that is not nullable got null elements, which null safety says it cannot hold.
  Nothing checked them: a read gave a null where the type promises a value, and the failure came later, elsewhere;
- an array of structs (a value array) got records no constructor made. The runtime marks them absent, so a read throws
  rather than showing a zeroed struct, but the failure is again at the read, not at the call that made the hole;
- an enum array got a tag nothing constructed, and an array of a type parameter whatever its representation zeroes to,
  which differs between specializations.

The code relied on this. Of the 305 `resize` calls the compiler and the standard library typed, 219 were on an element
with a natural default (`Int`, `Float`, `Bool`, a nullable or `Dynamic`). Of the other 86, 41 were `resize(0)`, which
only empties the array, and 45 took a computed length. Most of those only ever shortened (`HlLower` trimming its
instructions, `TypingSession` popping its context stack); some grew and filled every slot afterwards
(`IrBodyBuilder`'s value columns, `IrFunctionStages`' output); a few left holes on purpose (`SourceAnchor` and `IrSymbol`
chunks that their lookups test for null, the query answers of `ComputedQueryKind`). The packages held about 190 more
calls, the tests 58.

## Decision

1. **An element type has a natural default, or none.** The natural default is 0 for every integer and float type (sized
   ones included), false for `Bool`, and null for a nullable type and for `Dynamic`. An abstract has its representation's,
   except an enum abstract, whose zero may be no case. Every other type has none: `String`, classes, interfaces, structs,
   enums, anonymous structures, maps, functions and type parameters.

2. **`resize(length)` is only for an element type with a natural default.** It shortens the array, or lengthens it with
   the natural default, as before. On any other element type it is a compile error (E1035), whether or not the call would
   grow the array at run time, naming the forms below. `new Array<T>(length)`, which makes `length` elements, follows
   the same rule unless the length is the literal 0.

3. **`resize(length, fill)` grows any array.** The runtime resizes the array, growing its storage once, and each new
   element is then assigned `fill` (a struct copied, a reference shared, as any assignment does) before any code can
   read it. Shortening ignores `fill`. `fill` is typed as the element type: a fill that does not convert to it is the
   ordinary argument error.

4. **`truncate(length)` shortens any array.** It keeps the first `length` elements; an array already that short is left
   as it is, so it never makes an element. `resize(0)` on an element type with no natural default becomes `truncate(0)`,
   and so does every other: `haxeon lint` reports `resize(0)` (rule `resize-to-empty`) and `--fix` rewrites it, so an array
   is emptied one way whatever its element type.
   `IrColumn`, the compiler's integer column, has the same `truncate`, so code that empties columns and arrays together
   reads the same.

5. **Holes are written as nullable elements.** A table that is allocated ahead and filled later is an `Array<Null<T>>`,
   and its read checks for null where the type says one can be: `SourceAnchor` and `IrSymbol` chunks, the query answers
   (`ComputedQueryKind.value`), the interned IR types (`IrTypeIds.type`), the UI's default style values by slot, and the
   root slots the FFI emitter generates for struct fields. An array preallocated only to be filled slot by slot is built
   in order instead (`Scope.visibleValues`, `IrFunctionStages`, the hit path), or from an index table with a natural
   default (`AssemblyOrder.arranged`).

6. **Generic code follows the same rule.** A type parameter has no natural default, so `resize(length)` on an
   `Array<T>` of a function's type parameter is an error in the generic body, not only in some of its specializations. A
   class's type parameter is typed as `Dynamic` inside the class today, so there the rule holds for each specialization
   the compiler makes of the class and not for an erased class; it reaches the class body once class type parameters are
   typed as themselves.

7. **A built-in method may declare more than one form.** `resize`'s two forms are two signatures, not one with an
   optional `?fill:T`: an optional parameter is a `Null<T>`, null meaning "not given", which is right for `slice`'s end
   and wrong for a fill that has no default to fall back on. `@:overload(function(arguments) {})` on a built-in method the
   compiler implements gives it another parameter list, sharing the method's type parameters and result, and a call takes
   the first form its argument count fits. Only built-in methods may have one (a compile error elsewhere), and forms are
   chosen by count alone, never by argument types.

8. **No grace period.** The old form on an element with no default is an error from the change that lands this; there
   is no deprecation warning and no alias (the project's rule on renames).

9. **The runtimes keep their one growth step.** Both forms use the runtime's resize, which allocates once; the fill form
   writes every new element before control returns to the program, so no element the program can read is one no code
   wrote. The runtimes need no fill primitive of their own, and growing by 8 or by 1024 elements allocates the same.

## Gates

- `tests/programs/array-resize.hx` covers the natural defaults and `tests/programs/array-resize-fill.hx` covers
  `resize(length, fill)` and `truncate` for `String`, `Float`, a class, a struct (its fill copied), an enum and a type
  parameter, with an alias that sees the growth and a `truncate` past the length, on HashLink, both Wasm backends and AOT.
- `TestMain` checks E1035 for `String`, a class, a struct, an enum, an enum abstract and a type parameter (with a
  `resize(0)` among them), the fill's type, a call no form fits, and `@:overload` outside a built-in method.
- `SourceEnumTagMain` checks that `resize(count, fill)` allocates the same for 8 and 1024 elements.
- The self-compile, the package checks and the test driver pass after the migration.

## Consequences

- An array element a program can read is a value of its type, or a nullable element the type says may be null.
- Three ways of making holes remain. An `Array<Dynamic>` view of a value array can still grow it (the view is the
  escape hatch, and a read of the absent record through the typed array throws). An index write past the end
  (`values[10] = x` on a shorter array) still grows the array with the slots between, a gap in this rule that needs its
  own decision. And `resize(length)` in an erased generic class is not checked (decision 6).
- Code ported from Haxe that grows an array of a non-nullable reference type with `resize(length)` no longer compiles.
  Haxe allows it; Haxeon picks the rule that keeps element types true and documents it here.
- Stock Haxe still builds the compiler: `src/import.hx` gives its arrays `truncate` there (and `tests/import.hx` and
  `tests/compiler/import.hx` to the tests it type-checks), and the compiler's own code grows arrays without the fill form,
  which stock Haxe's `resize` lacks.

## Alternatives considered

- **A zero value for every type.** A zeroed struct, an empty string, a first enum case. Rejected: it gives every struct a
  value its constructor did not make, and an "empty" value for a class does not exist.
- **A run-time check.** `resize(length)` throws when it would grow an array with no natural default. Rejected: the type
  decides the question, so the typer should answer it; a run-time check fails only on the paths a test reaches.
- **Keep the holes.** Leave `resize` as it was and document that the new elements are null. Rejected: it is a hole in
  null safety that every reader of the array has to know about.
- **Only `resize(length, fill)`.** Drop `resize(length)` for every type. Rejected: 219 calls on numbers and flags would
  all spell out a zero that the type already implies.
- **Grow by pushing `fill`.** Rejected: it reallocates as the array doubles, so the fill form would cost more than the
  natural-default form for the same growth.
- **Make an optional parameter mean "may be omitted", typed as written.** As a language-wide rule it would leave an
  omitted argument with no value the callee can see, and need default values everywhere; for built-in methods alone it
  would give them a rule ordinary functions do not follow. The fill is a second form, so it is declared as one.
