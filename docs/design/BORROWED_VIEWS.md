# Borrowed views (design note)

Status: designed 2026-12-28. Phase 1 has landed: the `@:borrowedView` mark, its checker (`E1037`,
`src/compiler/types/analysis/BorrowedViews.hx`) and one marked type, `std.fs.MappedView`. Phases 2 to 4 (section 6) are
proposals.

**Problem.** A view reads memory another value owns: a file's mapping, an arena's chunk, an array's lane. Kept in a field, it
outlives its owner's `dispose()` or `reset()`. Today that is a run-time matter: a mapped view throws, and an arena view kept
across `reset()` reads whatever the arena holds next, which nothing reports ([ARENAS.md](../reference/ARENAS.md)). It also
costs speed and memory: a mapping whose bytes may have been kept cannot be unmapped at `dispose()`, only evicted.

**Decision.** A type can be declared a *borrowed view*. Its values live on the stack only: in locals, arguments and results. The
compiler rejects every use that would keep one (`E1037`), and a view made from a `scoped` binding cannot leave the binding's
block. The model is C#'s `ref struct` with `Span<T>`: the restriction belongs to the *type*, so it is written once, by the
library.

**No lifetimes.** There is no `'a`, no lifetime parameter and no relation between signatures to write or infer. What that gives up
is section 5.

## 1. The mark

```haxe
@:borrowedView
struct MappedView {
	final file:MappedFile;
	final start:Int;
	public final length:Int;
}
```

The mark goes on a struct or an abstract. `@:borrowedView` and not `@:borrowed`, which already says that a `Disposable` is lent and
not owned. A `borrowed struct` keyword form is left for when phase 2 shows the mark is wanted outside the library.

`Null<View>` is a view too. A type that holds one, `Array<View>` or `{v:View}`, is not a view: it is an error wherever it is
written or inferred.

## 2. What is allowed and what is not

| Use | |
|---|---|
| A local, reassigned or not, nullable or not | allowed |
| An argument, of any function, method or function type | allowed |
| A result, made from an argument, a field's owner or another view (`view.slice(1, 4)`) | allowed |
| A field of another `@:borrowedView` struct | allowed: the holder is as confined as what it holds |
| A capture by a closure that is only borrowed: a parameter not marked `@:escaping` | allowed |
| A result that reads a `scoped` binding of the function | rejected |
| Assignment to a variable declared outside the `scoped` binding's block | rejected |
| The value of a block expression that ends the `scoped` binding | rejected |
| A field of a class or of a plain struct, a static, a module variable | rejected, at the declaration |
| An enum case's argument | rejected, at the declaration |
| An element, key or value of an array, map or iterator; a structure's field | rejected |
| A type argument: `Result<View, E>`, `identity<View>(v)` | rejected |
| Conversion to `Dynamic` or an interface | rejected |
| `throw` | rejected |
| A capture by any other closure: returned, stored, passed `@:escaping`, or held in a local | rejected |

Two of these are stricter than safety needs, for a simpler rule:

- **Type arguments.** A generic body is checked once, for every type its parameters stand for. It may store its `T`, so `T` cannot be
  a view. C# began here and added `allows ref struct` ten years later; the like would be a constraint, `T:Borrowed`, under which
  the body is checked as if `T` were a view.
- **Closures in locals.** `var read = () -> view.length` is rejected even where `read` is only called. The closure analysis (`E1034`)
  classifies parameters, not locals.

### Why arguments need no annotation

A `Span` parameter needs `@:scoped` ([ADR 0029](../adr/0029-span.md)) because `Span` is a class, which a callee may keep. No
callee can keep a borrowed view: every place it could put one is an error in its own body. So a call lends by default, and the
caller needs to know nothing about the callee except whether its result may read the argument, for which the answer is always
taken to be yes.

## 3. With `scoped var`

`scoped var` says when memory ends; the mark says what must not be read after that.

```haxe
function magic(path:Path):Result<Int, IoError> {
	scoped var file = MappedFile.openRead(path)?;
	var head = file.view(0, 16);  // reads `file`
	return Ok(head.getInt32(0));  // an Int: nothing of the view leaves
}

function bad(path:Path):MappedView {
	scoped var file = MappedFile.openRead(path).unwrap();
	return file.view().slice(0, 4);  // E1037: returned past the scoped binding "file"
}
```

A view's *origin* is the innermost `scoped` binding its value could read:

- of a local, what was assigned to it, over all its assignments (a fixed point, so order and loops do not matter);
- of a conditional, that of either branch;
- of anything else that gives a view, that of every operand that can hold a reference. A number, a `Bool` or a `String` cannot, so
  `kept.slice(short.get(1), 2)` reads what `kept` reads and not what `short` does.

The view may go wherever its origin is still open. With no `scoped` origin it may be returned: its owner is the caller's, or
the collector's.

`defer file.dispose()` gives no origin. It is a statement about a value and not about a binding, and the function may have other
plans for it.

## 4. With `T:Portable`

The two marks answer different questions, and a type can have either, both or neither:

- `Portable` is about a value's *content*: numbers only, a C layout, no reference in it, so it may be put in raw memory.
- A borrowed view is about a value's *place*. It holds a reference or an address, so it is never `Portable`.

So an arena cannot hold a view (`arena.alloc<MappedView>` fails `T:Portable` first), and a view of portable elements,
`ArenaSlice<T:Portable>`, can be marked: `T` is what it reads, not what it holds. The mark belongs to the declaration and not to
the type argument, so `ArenaSlice<Vertex>` is a view whatever `Vertex` is.

## 5. What is not caught

- **`reset()` and `dispose()` while a view is live.** `var v = arena.allocBytes(8); arena.reset(); v.get(0)` type-checks. It is a use
  after the end of a region within one function, which takes lifetimes or a borrow checker. The mark narrows the bug from anywhere
  in the program to one stack, and `MappedView` still throws.
- **An owner reached through another object.** A view made through a wrapper that was given the `scoped` value has no known origin.
- **`defer x.dispose()`** (section 3).
- **`await`.** A view held across an `await` lives in the function's frame on the heap. It is not rejected yet; C# rejects it.
- **Reflection and native code** see the struct's fields.

None of these is memory-unsafe for the types marked so far, whose reads are bounds-checked against an owner that knows it has ended.

## 6. Phases

1. **Landed.** The mark, the rules of section 2, and `MappedView`. The type is new, so no code breaks.
   `MappedFile.view()` can unmap at `dispose()` because of it; `bytes()`, whose result may be kept, cannot.
2. **Arena views**: `ArenaBytes`, `ArenaInts`, `ArenaFloats`, `ArenaSlice<T>`. This breaks code: ARENAS.md documents that they may be
   put in typed arrays and boxed, and tests do. It takes a deprecation first: the same check as a warning on these types for
   a release, then the mark. Code that keeps an array of slices keeps offsets instead, or says `toBytes()`.
3. **`Span<T>`** becomes a struct with the mark. `@:scoped` on its parameters then says nothing the type does not, and `E1036` is
   retired in favour of `E1037`. `NativeSpan` stays the class that may be stored. The FFI's `_span` companions keep their
   signatures.
4. **`Bytes.viewStructs`** gives a `Bytes`, which cannot be marked: it is the type everyone stores. It needs a result of its own, a
   `BytesView` that takes the reading half of `Bytes`, with `toBytes()` to keep a copy. The present function stays, for native
   calls that take `Bytes`, until those take a `BytesView`.

`await` and the `T:Borrowed` constraint can come with any of them.

## 7. How it is checked

- **Declarations**: fields as `ProgramTyper` types them, enum cases in `ProgramDeclarationValidator`, argument and result types
  with the body.
- **Bodies**: once per source function, on the typed body, and once per lambda. A body names its types in one table, which is
  scanned first; only a body with a view in it is decoded and walked. A specialization is not checked again.
- **Type arguments**: where a generic function is specialized, at the call.
- **Incremental compiles**: a body that uses a type has read the declaration, mark included, so adding the mark to a type checks its
  users again, in other modules too (`tests/compiler/BorrowedViewsMain.hx`).
