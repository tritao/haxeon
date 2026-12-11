# Native values and memory

Haxeon keeps GC-managed objects and native memory as separate representations.
Ordinary Haxe classes are GC-managed references. Their object headers, identity,
and lifetime belong to the HashLink runtime.

An ordinary `@:value` class remains a HashLink value structure. It does not
promise a C layout. Adding `@:repr("C")` to an `@:value` class instead declares
a distinct native record:

```haxe
@:value
@:repr("C")
class Vec2 {
	public var x:Float32;
	public var y:Float32;
}
```

Native records have no HashLink object header, GC metadata, object identity,
inheritance, or virtual dispatch. Their size, alignment, and field offsets are
target-specific C ABI facts. Haxe-declared records use `HxiAbi`, the same
classifier used for HXI-imported C records; HXI's Clang-reported record sizes
and offsets remain authoritative for imported declarations.

Native records can be used only through pointers. They cannot be constructed,
passed, returned, or stored by value as Haxe runtime values. Supported record
fields are fixed-width scalars, target-defined C scalar aliases, `Int`, `Float`,
`Bool`, pointers, and nested native records. Strings, arrays, ordinary classes,
closures, `Dynamic`, and all other GC-managed references are rejected. Fixed
arrays and automatic field syntax are not implemented yet.

A managed `Array<UInt32>` uses a bit-preserving 32-bit carrier. A field may hold a nullable reference to that array:
`Null<Array<UInt32>>` represents either no array or the same managed array storage. This does not make a nullable
`UInt32` scalar or arrays of other native-only scalar types into supported managed values.

## Raw pointers

`runtime.memory.RawPtr<T>` is a non-owning pointer to unmanaged storage. It has
the HashLink `Bytes` pointer ABI representation. The initial API is:

```haxe
RawPtr.nullPtr()       // requires a RawPtr<T> result context
p.isNull()
p.load()               // scalar or pointer pointee only
p.store(value)         // scalar or pointer pointee only
p.offset(elements)
p.byteOffset(bytes)
p.castTo()             // requires a RawPtr<U> result context
```

Pointer offsets and memory accesses are explicit SSA instructions. HL lowering
uses HashLink's existing untyped memory opcodes; byte offsets use its existing
`std.bytes_offset` operation. Native record fields are accessed by adding the
constant returned by `offsetof<T>("field")` and casting to a pointer to the
field type. For a pointer-valued field, that means a `RawPtr<RawPtr<U>>` to load
or store the `RawPtr<U>` value.

Raw pointers do not own their targets, keep them alive, or prevent invalidation.
The compiler does not infer ownership, borrowing, or lifetimes. A pointer becomes
invalid when its owning arena is reset or disposed.

## Spans

`runtime.memory.Span<T>` is `length` values of `T` at `base`, read with a
bounds check, on HashLink and both Wasm targets. Its `owner` holds the start of
the collector block `base` lies in, so a span keeps that memory alive; it is
null for memory the collector does not own, such as an arena's.

```haxe
var span = new Span<Int32>(pointer, count, RawPtr.nullPtr());
span.length;
span.get(index)         // bounds-checked read of a scalar element, in one operation
span.at(index)          // bounds-checked RawPtr<T>
span.slice(start, count) // the same memory and owner
span.toArray()          // a managed copy
```

An index or range outside the span raises `RuntimeError(IndexOutOfBounds)`, as
an array read does. `get` is expanded by the compiler at each call; `at`,
`slice` and `toArray` are `SpanMethods`, static extensions of every span. Both
read the element's layout where its type is known, so a generic class's own
methods, whose type parameters are erased, cannot call them on a `Span<T>`.

## Scoped spans

A parameter marked `@:scoped` borrows its span only for the call. The caller may lend a span whose memory lives only as long as the
call, and the compiler proves the function does not keep it:

```haxe
function sum(@:scoped span:Span<Int32>):Int {
    var total = 0;
    for (index in 0...span.length)
        total += span.get(index);
    return total;
}

function tail(@:scoped span:Span<Int32>):Int {
    var rest = span.slice(1, span.length - 1); // scoped too
    return sum(rest) + rest.toArray().length;
}
```

Inside the function the span can be read (`get`, `length`, `at`, `toArray`),
sliced, bound to locals, compared, passed to another `@:scoped` parameter, and
captured by a lambda that is itself only borrowed, such as one passed to
`filter`. A local given a scoped span, and the span a call returns when it is
given a scoped span (`slice`), are scoped as long as it. Every use that could
keep it past the call is error `E1036`: returning or throwing it, storing it in
a field, static, array, map or object, assigning it to a variable of an
enclosing function, converting it to `Dynamic` or an interface, calling a method
on it, passing it to a parameter that is not `@:scoped`, or capturing it in a
lambda that may outlive the call. Only a `Span`, a subclass of one or a nullable
one can be marked.

The mark is part of the function's type. A callback type can borrow its span,
`(@:scoped span:Span<T>) -> R`, and a lambda written for it borrows the span it
is given. A function that may keep its span does not convert to such a type,
and an override or interface implementation may add the mark but not drop it.
The `RawPtr` behind a span (`base`, `at`) is not tracked, as no raw pointer is:
a span built from it is its builder's to vouch for.

## Native spans

`runtime.memory.NativeSpan<T>` is a borrowed, read-only view of `length()`
consecutive values of `T` in native memory: a `Span<T>` with no collector owner
and, optionally, a `NativeSpanOwner`. It never copies, frees, or keeps alive
the memory it views.

```haxe
var span = new NativeSpan<Float>(pointer, count, owner); // owner is optional
span.length();
span.get(index)         // bounds-checked read of a scalar element
span.at(index)          // bounds-checked RawPtr<T>, e.g. to a native record
span.data()             // the unchecked base address
span.slice(start, count)
span.ownedBy(owner)     // the same view, readable only while owner is open
span.toArray()          // a managed copy
span.asSpan()           // the plain Span<T>, without the owner check
span.borrow(s -> ...)   // the plain Span<T>, scoped to the callback
```

An owner is a subclass of the abstract class `NativeSpanOwner`. Its
`dispose()` closes it once and then calls `release()`, which a subclass
overrides to free the memory; `isClosed()` reports when the memory may no
longer be read, and reads through a span with a closed owner throw. Reads
out of bounds raise `RuntimeError(IndexOutOfBounds)`, as a `Span`'s do.
`asSpan()` gives code that takes a `Span<T>` the same memory without a copy;
its reads do not check the owner, so, as `data()`, it is valid only while the
native span is open. `borrow(body)` checks the owner once and calls `body`
with the plain span as a [scoped span](#scoped-spans), so its reads check only
their bounds and the compiler rejects keeping it past the callback. The owner
holds the memory open while `body` runs: `dispose()` throws, leaving it open,
until `body` returns or throws (`isBorrowed()` says whether a borrow runs).
The guard costs a counter on entry and exit of each borrow of an owned span,
none per read. FFI
functions produce spans from `@span` pointer results and accept scoped spans
through `_span` companions (see [Arrays](C_HEADER_FFI.md#arrays)), so a
native span goes back to native code as `span.borrow(s -> lib.f_span(s))`. Native scalar element types such
as `UInt16` can be viewed and passed on, but not yet read with `get`, since
they cannot be returned as Haxe values.

## Layout queries

These operations resolve against the selected target ABI and become integer
constants during typing:

```haxe
sizeof<Vec2>();
alignof<Vec2>();
offsetof<Vec2>("y");
```

Use `@:assertLayout(size, "field", offset, ...)` on a native record to
check its size and selected field offsets during type checking. It uses the
same target ABI as `sizeof` and `offsetof`. This is useful when a generated
record must match a shader block or a layout defined outside Haxeon.

The CLI uses a registered HXI target when present. Otherwise `wasm32` and
`wasmgc` select the 32-bit profile, while `hl` selects the 64-bit profile
(`wasm64` is rejected until it is implemented). `native-abi-target` selects an
explicit target triple, such as `x86_64-pc-windows-msvc`. Direct library typing defaults to the portable 64-bit
profile unless the caller supplies a target.

## NativeArena

`runtime.memory.NativeArena` uses aligned bump allocation over non-moving blocks:

```haxe
final arena = new NativeArena();
var one:RawPtr<Vec2> = arena.alloc();
var many:RawPtr<Vec2> = arena.alloc(32);
arena.reset();
arena.dispose();
```

The pointee type is inferred from the expected `RawPtr<T>` type. `reset()` makes
all existing pointers invalid and allows the blocks to be reused. `dispose()`
releases every block and is safe to call repeatedly. Allocation count must be
positive, and the current implementation supports alignments up to 16 bytes.
There is no individual `free` operation, and nothing checks what still points
into a block: a `RawPtr` kept past `reset()` or `dispose()` dangles, which is the
caller's bug. (The compiler's managed `Arena`, any object with a checked release,
is the other kind.)

Haxeon performs layout-based alignment, bump advancement, block growth, and
reset. The only new native runtime operations acquire and release raw backing
blocks with `malloc` and `free`. This implementation currently targets
HashLink; it does not change the HashLink fork. HXI-imported records already
share the native ABI layout classifier, while unifying their public pointer and
record projections is still future work.

## HashLink Strings

On HashLink, a Haxeon `String` is the VM's `vstring`: its UTF-16 data, its length in code
units, and a third field without a name holding the hash string maps use, 0 until a map first computes it. Natives see
the same `_STRING` type as stock HashLink; signatures name only the data and the length, so a library built for stock
Haxe output loads unchanged, and a stock Haxe program, whose `String` has two fields, runs on the fork and is hashed on
every lookup instead.

- A String's text never changes once it is visible, so the cached hash stays right. A native that builds a String fills
  its data before any map sees it, and never writes into a String it did not just allocate.
- A field without a name has storage but no lookup entry, so reflection and dynamic access see only `bytes` and
  `length`, as on stock HashLink.
- String maps take the String itself (`hl_hbget_s`, `hl_hbexists_s`, `hl_hbset_s`, `hl_hbremove_s`).
- String constants list all three fields, the hash as 0; the loader also zeroes a constant object before filling it.

## Deliberate exclusions

The first foundation does not add general-purpose allocation, ownership or
borrow checking beyond scoped span parameters, pinning, GC write barriers, atomics, TLS, executable memory,
`unsafe {}` syntax, fixed arrays, automatic `p.ref.field` access, aggregate
by-value calling conventions, or changes to the HashLink fork. The first
acceptance point is a Haxe-declared, GC-free C record whose layout agrees with
the ABI classifier, manipulated through `RawPtr<T>` in stable aligned arena
storage, with corresponding HXI layouts calculated by that same classifier.
