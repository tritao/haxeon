# Borrowed views (design note)

Status: designed 2026-12-28. All phases have landed: the `@:borrowedView` mark, its checker (`E1037`,
`src/compiler/types/analysis/BorrowedViews.hx`), the check of what is read after its memory ended (`BorrowedViewFlow.hx`), and the
marked types, one for each kind of memory, and two that read them as text or as a list:

| View | Reads | Made by |
|---|---|---|
| `std.bytes.BytesView` | any bytes, read-only | `bytes.view()`, `BytesView.of`, `MappedFile.view()`, `ArenaSlice.asView()`, `BytesBuffer.asView()`, `BytesView.viewStructs` |
| `std.memory.ArenaSlice<T>` | an arena's memory, as flat values, read and written | `Arena.alloc<T>`, `allocBytes` |
| `std.memory.ArenaList<T>` | a list of flat values that grows in an arena | `Arena.list<T>` |
| `std.text.StringView` | any bytes, or a `String`, as UTF-8 text | `StringView.ofUtf8`, `string.view()` |
| `std.collections.Span<T>`, `ReadonlySpan<T>` | part of an `Array<T>`, whatever `T` is | `Span.of`, `array.asSpan()` |

**Problem.** A view reads memory another value owns: a file's mapping, an arena's chunk, an array's lane. Kept in a field, it
outlives its owner's `dispose()` or `reset()`. Without the mark that is a run-time matter: a mapped file's view throws, and an arena view
kept across `reset()` reads whatever the arena holds next, which nothing reports ([ARENAS.md](../reference/ARENAS.md)). It also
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
struct BytesView {
	final bytes:Bytes;
	final offset:Int;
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
| A read after the owner's `dispose()`, `reset()` or `trim()`, on any way there, a loop's next round included | rejected |
| A read of a `BytesBuffer`'s view after a write to the buffer | rejected |
| A result that reads an owner a `defer` of the function ends | rejected |
| A read after an `await`, of a view made before it | rejected |
| A view used up before an `await`, or made after it | allowed |

Two of these are stricter than safety needs, for a simpler rule:

- **Type arguments.** A generic body is checked once, for every type its parameters stand for. It may store its `T`, so `T` cannot be
  a view. C# began here and added `allows ref struct` ten years later; the like would be a constraint, `T:Borrowed`, under which
  the body is checked as if `T` were a view.
- **Closures in locals.** `var read = () -> view.length` is rejected even where `read` is only called. The closure analysis (`E1034`)
  classifies parameters, not locals.

### Why arguments need no annotation

A `runtime.memory.Span` parameter needs `@:scoped` ([ADR 0029](../adr/0029-span.md)) because that `Span` is a class, which a callee may keep. No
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

function bad(path:Path):BytesView {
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

### Owners that end sooner

`scoped` is one way for memory to end. The checker also follows the body in the order it runs, and knows at each point which
views may have ended:

```haxe
function frames(arena:Arena):Int {
	var kept = arena.alloc<Int>(4), total = 0;
	for (round in 0...3) {
		var scratch = arena.alloc<Int>(8);  // made in each round
		total += scratch.length;
		total += kept.length;              // E1037: used after "arena.reset()", in the second round
		arena.reset();
	}
	return total;
}
```

- **Owners.** A view reads every object its making names: `arena` for `arena.alloc<Int>(4)`, `this.arena` for a field's, and what
  `view` reads for `view.slice(1, 2)`. Unlike a `scoped` origin this belongs to the value and not to the local, so a view assigned
  again reads its new owner alone.
- **What ends one.** A call of `dispose()`, `reset()` or `trim()` on the owner, on a local that is another name of it, or on an
  object it was reached through (`holder.dispose()` for `holder.arena`). The names are the rule: there is no mark for a method
  that ends memory.
- **What ends a buffer's.** For `std.bytes.BytesBuffer` also every method that changes it: `add...`, `write...`, `patch...`,
  `reserve` and `ensure`. Each may move the bytes to larger storage, or away from what `getBytes()` shared, and leave the view with
  the old. That one write moves nothing is not seen, so the view is made after the last. `writeTo`, `getBytes`, `rawBytes` and
  `length` end none, and `buffer.writeView(buffer.asView())` reads its view before it writes.
- **When.** After the call, on any way: past a branch that made it, in a loop's next round, in a `catch` of its `try`. A `defer` ends
  its owner where its block does, so a view cannot be returned past `defer arena.dispose()`.

### `await`

The locals of an `async` function are kept in its frame on the heap over an `await`, during which any code may run, so each view
ends there. One made before an `await` may be read until it, and one made after is new:

```haxe
async function send(arena:Arena, socket:Socket):Future<Int> {
	var head = arena.allocBytes(4);
	head.setStruct(0, 7);
	await socket.write(head.asView().toBytes());  // read before it waits
	var body = arena.allocBytes(8);      // a new view
	return body.length;                  // `head.length` would be E1037
}
```

An operand that waits for a later one is held too: `head.get(await next())` is rejected. A parameter that is a view is like a
local, so passing one to an `async` function is safe: the function runs to its first `await` at once and may not read it after.
A `defer` that reads a view is rejected in an `async` function that awaits, as it runs after.

## 4. With `T:Portable`

The two marks answer different questions, and a type can have either, both or neither:

- `Portable` is about a value's *content*: numbers only, a C layout, no reference in it, so it may be put in raw memory.
- A borrowed view is about a value's *place*. It holds a reference or an address, so it is never `Portable`.

So an arena cannot hold a view (`arena.alloc<BytesView>` fails `T:Portable` first), and a view of portable elements,
`ArenaSlice<T:Portable>`, can be marked: `T` is what it reads, not what it holds. The mark belongs to the declaration and not to
the type argument, so `ArenaSlice<Vertex>` is a view whatever `Vertex` is.

## 5. What is not caught

- **An end out of sight.** `finish(arena)`, where `finish` calls `arena.dispose()`, and the same call in a closure: a signature does not
  say what a function ends. This is what lifetimes or effects in signatures would add.
- **`arena.restore(mark)`.** It ends the views made since `save()` and not those before it, and the checker does not know which are
  which, so it takes none to end.
- **An owner reached through another object.** A view made through a wrapper that was given the owner has no known owner but
  the wrapper. An owner that is an array's element has none.
- **An owner given another value.** After `arena = new Arena()` nothing names the first one, and its views are not followed.
- **Reflection and native code** see the struct's fields.

None of these is memory-unsafe for the types marked so far. A `BytesView` and an `ArenaSlice` read through a `Bytes` object, which keeps
what owns the memory alive, and which whoever ends the memory leaves empty: a file's `dispose()`, an arena's `trim()` and `dispose()`. Each
read asks whether that object still has the view's bytes (`__bytes_held`), as the optimizer takes the length of one `Bytes` never to change, and
throws once it has not; a release build asks once before a loop in which nothing can give the memory back. At worst an arena view reads what
the arena holds there now. On Wasm, where all of this is the collector's memory, a late read finds what was there. A `Span` checks its
bounds against its array.

## 6. Phases

1. **Landed.** The mark, the rules of section 2, and a view of mapped files. `MappedFile.view()` can unmap at `dispose()`
   because of it; `bytes()`, whose result may be kept, cannot.
2. **Landed.** Reads after an owner ended and after an `await` (section 3), and the arena's views. A deprecation was planned first,
   the check as a warning for a release. Nothing in the repository kept one but tests, so the mark came at once. Code elsewhere
   that keeps an array of slices keeps offsets instead, or copies. `ArenaMark` is not marked: it is a position, which
   `restore` checks.
3. **Landed.** One view for each kind of memory: four public types in place of seven. `BytesView` took the place of `MappedView`, and
   with `ArenaSlice<UInt8>` that of `ArenaBytes`. `ArenaSlice<Int>` and `ArenaSlice<Float>` took that of `ArenaInts` and
   `ArenaFloats`: `getStruct<Int>` is the same checked read as `getInt32`. `std.collections.Span` and `ReadonlySpan` got the mark.

The `T:Borrowed` constraint is still to come.

### Why an arena's slice is not a `Span`

`Span<T>` is an `Array<T>`, an offset and a length. Its elements lie as the array lays them out, in the collector's heap, and may be
strings, objects or closures; it can be compared, searched and mapped over. `ArenaSlice<T>` is bytes of raw memory in `T`'s C layout,
and `T` may hold no reference. One type for both would hold either kind of storage and ask which at each read and write, in every loop
over an array, or copy the arena's values into an array. So there are two, each with one generic form, and neither boxes.

### Why `runtime.memory.Span` is not marked

It was to become a struct with the mark, which would have retired `@:scoped` and `E1036`. It stays the class it is:

- Storage extends it: `IntColumn`, `ByteColumn`, the compiler's `IrColumn` and `NativeSpanView`. Those are objects that live in
  fields and own or grow the memory, which a borrowed view may not.
- The runtime reads an element in one operation by the object's first fields (`vspan`, ADR 0029), and a column grows in place.

So a stored span is right for some memory and wrong for other, which `E1037` cannot tell, as it is about the type. `@:scoped` says it
for one parameter, and is what the FFI's `_span` companions and `NativeSpan.borrow` take. `E1036` and `E1037` do not overlap.
`haxeon-ui`'s `LayoutSceneStore` kept four plain spans over its session's native memory. They are `NativeSpan` now, the type for
native memory that is stored.

### What stays unmarked

These keep their memory alive, so one that is stored is never wrong about whose memory it reads:

- **`Bytes.viewStructs<T>`** gives a `Bytes` that keeps the array's memory alive, also after the array grew and left it
  ([UNBOXED_STRUCT_ARRAYS.md](UNBOXED_STRUCT_ARRAYS.md), "It cannot dangle"). It is what a buffer upload or a C function takes,
  and `Bytes` itself is the type everyone stores. `BytesView.viewStructs<T>` reads the same memory as a borrowed view.
- **`MappedFile.bytes()`** and the static **`Bytes.view(bytes, offset, length)`**, likewise: the mapping is not unmapped while its
  `Bytes` are held.

`Span` keeps its array alive too, and was unmarked for that reason. It is marked for what a stored one still gets wrong, its bounds
once the array has grown or shrunk, and so that every view is held to one rule. No package stored one.

## 7. How it is checked

- **Declarations**: fields as `ProgramTyper` types them, enum cases in `ProgramDeclarationValidator`, argument and result types
  with the body.
- **Bodies**: once per source function, on the typed body, and once per lambda. A body names its types in one table, which is
  scanned first; only a body with a view in it is decoded and walked. A specialization is not checked again.
- **What ended**: the same bodies are walked once more in the order they run, each loop until a round adds nothing. An `async` body is
  met lowered, as the states of a `switch`; its step's plan (`AsyncPlan`) says which states begin after an `await`, and the array
  that holds a local over one is read as the local.
- **Type arguments**: where a generic function is specialized, at the call.
- **Incremental compiles**: a body that uses a type has read the declaration, mark included, so adding the mark to a type checks its
  users again, in other modules too (`tests/compiler/BorrowedViewsMain.hx`).
