# Native values and memory

Haxeon keeps GC-managed objects and native memory as separate representations.
Ordinary Haxe classes are GC-managed references. Their object headers, identity,
and lifetime belong to the HashLink runtime.

For a value you can copy in Haxeon and also access through a pointer, use a
`struct` with a flat layout. Haxeon infers the layout from its fields; use
`@:flat` to require a type without managed references or `@:portable` to also
rule out pointers and target-dependent widths. Generic functions can require
`T:Flat` or `T:Portable`. Use the latter for [arena scratch storage](ARENAS.md).

For an **address-only** C record, add `@:repr("C")` to an `@:value` class instead:

```haxe
@:nullSafety(Off)
@:value
@:repr("C")
@:assertLayout(8, "y", 4)
class Vec2 {
	public var x:Float32;
	public var y:Float32;
}
```

In a strict project, limit `@:nullSafety(Off)` to this address-only declaration.
The checker otherwise requires initial values for these fields (`E1005`), but
native value fields reject initializers (`E1022`). Initialize the memory before reading it.

Native records have no HashLink object header, GC metadata, object identity,
inheritance, or virtual dispatch. Their size, alignment, and field offsets are
target-specific C ABI facts. Haxe-declared records use `HxiAbi`, the same
classifier used for HXI-imported C records; HXI's Clang-reported record sizes
and offsets remain authoritative for imported declarations.

Native records can be used only through pointers. They cannot be constructed,
passed, returned, or stored by value as Haxe runtime values. Supported record
fields are fixed-width scalars, target-defined C scalar aliases, `Int`, `Float`,
`Bool`, pointers, and nested native records. Strings, arrays, ordinary classes,
closures, `Dynamic`, and all other GC-managed references are rejected.

The fixed-width scalars `Int8`, `UInt8`, `Int16`, `UInt16`, `UInt32`, `UInt64` and
`Float32` are also ordinary runtime values, including as array elements and
nullable values. `Int32` and `Float64` are aliases for `Int` and `Float`.
Target-specific C types such as `CLong` remain native-memory types.

## Raw pointers

`runtime.memory.RawPtr<T>` is a non-owning pointer to unmanaged storage. It has
the HashLink `Bytes` pointer ABI representation. The initial API is:

```haxe
RawPtr.nullPtr()       // requires a RawPtr<T> result context
p.isNull()
p.load()               // scalar, pointer or flat struct, by value
p.store(value)         // copy into native storage
p.offset(elements)
p.byteOffset(bytes)
p.castTo()             // requires a RawPtr<U> result context
```

For a flat struct, a generic instance such as `Pair<Int, Float>` included, `p.ref.child.x = 1` writes directly to a nested field.
In contrast, `var copy = p.load(); copy.child.x = 1;` changes the copy;
write it back with `p.store(copy)`. For an address-only record, access a field by adding the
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
span.get(index)         // bounds-checked read
span.set(index, value)  // bounds-checked write to writable storage
span.at(index)          // bounds-checked RawPtr<T>
span.slice(start, count) // the same memory and owner
span.toArray()          // a managed copy
```

An index or range outside the span raises `RuntimeError(IndexOutOfBounds)`, as
an array read does. The compiler expands `get` at each call. The `at`, `set`,
`slice` and `toArray` extensions specialize where the element layout is known.
For an erased class type parameter, move layout-dependent work to a generic function.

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
native span goes back to native code as `span.borrow(s -> lib.f_span(s))`.
`get` can return sized scalars such as `UInt16` and copies of flat structs.

## Layout queries

These operations resolve against the selected target ABI and become integer
constants during typing:

```haxe
sizeof<Vec2>();
alignof<Vec2>();
offsetof<Vec2>("y");
```

A generic struct has a layout for each instance whose fields are flat: `sizeof<Pair<Int, Float>>()` is 16, and `sizeof<Pair<UInt8, T>>()`
in a generic function is that of each `T`. `Bytes.sizeOf`, `Bytes.alignOf`, `RawPtr` and an arena's slices use the same layout. A
property without storage takes no room in any struct. `RawPtr.ref`, `@:assertLayout` and `typeInfo<T>()` use it too, for an instance and for
a struct that holds one: `typeInfo<Pair<Int, Float>>()` has the size, alignment and field offsets. A generic struct is no C type: a
`@:repr("C")` record cannot hold one.

Use `@:assertLayout(size, "field", offset, ...)` on a native record or a flat struct to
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
defer arena.dispose();
var one:RawPtr<Vec2> = arena.alloc();
var many:RawPtr<Vec2> = arena.alloc(32);
arena.reset();
```

The pointee type is inferred from the expected `RawPtr<T>` type. `reset()` makes
all existing pointers invalid and allows the blocks to be reused. `dispose()`
releases every block and is safe to call repeatedly. Allocation count must be
positive, and the current implementation supports alignments up to 16 bytes.
There is no individual `free` operation, and nothing checks what still points
into a block: a `RawPtr` kept past `reset()` or `dispose()` dangles, which is the
caller's bug. Unlike `std.memory.Arena`, this type does not implement `Disposable`:
use `defer` rather than a `scoped var`.

## HashLink Strings

Haxeon's HashLink runtime stores NUL-terminated UTF-8 in `vstring.bytes`, but
`length` counts UTF-16 code units. Two unnamed fields hold the cached hash
and the byte count (`byte_length`). A native must not interpret `bytes` as
stock HashLink UTF-16 data, use `length` as a byte count, or mutate published
strings. Native code supporting both layouts can test `hl_string_is_utf8()`
before accessing the fourth field. Use [Bytes](BYTES.md) for binary content.
