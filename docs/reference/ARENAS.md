# Arenas

`std.memory.Arena` hands out scratch memory by moving a position: bytes, 32-bit integers, 64-bit floats and flat
structs, given back all at once rather than one by one. An allocation makes no object, and on native targets growing the
arena takes nothing from the collector either. A loop reuses the arena's chunks with `reset()`.
The arena is the same on HashLink, C, wasm32 and Wasm GC.

```haxe
import std.memory.Arena;

function smooth(arena:Arena, samples:Array<Float>):Float {
	var mark = arena.save();
	defer arena.restore(mark);
	var window = arena.alloc<Float>(samples.length);
	for (index in 0...samples.length)
		window.set(index, samples[index] * 0.5);
	var sum = 0.0;
	for (index in 0...window.length)
		sum += window.get(index);
	return sum;
}
```

## Allocating

| Method | Answers |
| --- | --- |
| `new Arena(initialCapacity)` | an arena whose first chunk has `initialCapacity` bytes (64 KiB unless given) |
| `alloc<T>(count)` | an `ArenaSlice<T>` of `count` values of the flat type `T`, a number or a struct, each `Bytes.sizeOf<T>()` bytes, aligned to `Bytes.alignOf<T>()` |
| `allocBytes(byteLength, align = 8)` | an `ArenaSlice<UInt8>` of `byteLength` bytes, starting at a multiple of `align`, a power of two up to 4096 |
| `list<T>(capacity)` | an empty [`ArenaList<T>`](#a-list-that-grows), which grows in the arena |
| `usedBytes()`, `capacityBytes()` | the bytes allocated (with alignment padding) and the bytes the chunks hold |

`ArenaSlice<T>` is the one view of memory an arena gives. It is a struct value: a chunk, an offset and a length. Copying a slice copies those
fields, not the values. It is a [borrowed view](#what-a-view-may-not-do), which stays in locals, arguments and results.

| On an `ArenaSlice<T>` | Does |
| --- | --- |
| `length`, `isEmpty()`, `get(index)`, `set(index, value)` | reads and writes as an array does; an index outside the slice throws, even where its chunk goes on |
| `fill(value)`, `clear()` | sets every value, or every byte to zero |
| `slice(start, length)` | part of it, over the same memory |
| `asView()` | its bytes as a [`BytesView`](BYTES.md), to read other numbers from them (`getInt32(position)`), or to copy them (`toBytes()`) |
| `setStruct(position, value)` | writes a number or a flat struct at a byte position, whatever `T` is; the value's type says how many bytes |
| `setBytes(position, view)` | copies a `BytesView`'s bytes there |

Memory comes in chunks, which hold no pointers, so the collector never scans them. Each new chunk is twice the last, or as large as
an allocation that needs more. An arena holds less than 2 GiB. A chunk's memory is zero when it is made; memory used again keeps
what was written there last, or is zero after a `reset`.

On native targets a chunk of 64 KiB or more is memory of the system's (`mmap`, `VirtualAlloc`), which takes up room only once it is
written, and a smaller one is `malloc`'s. Either goes back as soon as the arena gives it up, without a collection. Arenas
dropped without `dispose` keep theirs until a collection; once all arenas hold 256 MiB, the next chunk brings it. On Wasm a chunk is the
collector's memory.

## A list that grows

`arena.list<T>(capacity)` is a `std.memory.ArenaList<T>`: a list of the flat type `T` whose values, length and place all lie in the arena. It
makes no object, and all of it is `@:noGc`.

```haxe
import std.memory.Arena;
import std.memory.ArenaList;

@:noGc function evens(values:ArenaSlice<Int>, into:ArenaList<Int>):Void
	for (index in 0...values.length)
		if (values.get(index) & 1 == 0)
			into.push(values.get(index));
```

| On an `ArenaList<T>` | Does |
| --- | --- |
| `length`, `capacity`, `isEmpty()` | how many values it holds, and how many before it grows |
| `push(value)`, `pop()` | adds a value at the end; removes the last and gives it. `pop()` of an empty list throws |
| `get(index)`, `set(index, value)` | reads and writes as an array does; an index outside the list throws |
| `clear()` | removes every value, keeping the room |
| `asSlice()` | the values as an `ArenaSlice<T>`, the faster way to read many |

- A copy is the same list, not another: a function given one may push to it, and the caller sees the values.
- A `push` into a full list allocates twice the room from the arena and copies the values there. What it leaves behind goes back with
  the rest, at a `reset` or a `restore`, and is at most as much as the list then holds. A `capacity` that is enough avoids it.
- A slice from `asSlice()` stays over the storage the list had. After the list has grown, take it again.
- **A list made before a `save()` must not grow before the `restore(mark)`**: its new storage would be given back with the rest, and
  allocated over. The compiler does not see this. Give it the capacity it needs first, or make it after the mark.
- It is a [borrowed view](#what-a-view-may-not-do), as a slice is.

## Flat structs

`Arena.alloc<T:Portable>` requires a target-independent layout. `Flat` alone is not enough: a raw pointer is
flat but not portable. The `Bytes` operations underlying the slice also need a supported representation:
fixed-width numbers, `Bool`, abstracts over them or structs made of these, nested structs included.
The layout follows `sizeof` and `offsetof`. A generic struct qualifies when its fields do for its arguments: `Pair<UInt8, Int>` is 8
bytes, and `Pair<String, Int>` is rejected.

```haxe
struct Particle {
	public var x:Float32;
	public var y:Float32;
	public var alive:Bool;

	public function new(x:Float32, y:Float32, alive:Bool) {
		this.x = x;
		this.y = y;
		this.alive = alive;
	}
}

var particles = arena.alloc<Particle>(1024); // 12 bytes each, 4-aligned
particles.set(0, new Particle(1, 2, true));
var first = particles.get(0); // a copy, made of the bytes
```

| On | Answers |
| --- | --- |
| `Bytes.sizeOf<T>()`, `Bytes.alignOf<T>()` | the layout's size (padding included, a multiple of the alignment) and alignment, constants of the program |
| `bytes.getStruct<T>(pos)` | the value whose fields are the bytes at `pos` plus each field's offset, little-endian, nested structs in place |
| `bytes.setStruct<T>(pos, value)` | writes each field of `value` there; padding keeps what it held |

`getStruct` and `setStruct` check the value's whole range once, before any field, so one partly outside the bytes throws
and writes nothing. A value read is a copy: changing it changes nothing in the bytes. `T` may be a type parameter: each
specialization reads and writes its own type's fields, so the code is field and `Bytes` code on every target. Any other
`T` (a class, `String`, an array, a closure, `Dynamic`, a nullable or a struct holding one) is a compile error naming the
field; `alloc`'s `T:Portable` bound reports it at the allocation. A struct with no fields takes one byte, as `sizeof` says.
`ArenaSlice<T>` is an abstract of a struct, so its methods are made for each `T` and a slice, as every view, is no object.

## Giving memory back

| Method | Gives back |
| --- | --- |
| `save()`, `restore(mark)` | everything allocated after the mark; marks nest, and restoring an outer one ends the inner |
| `reset()` | everything, keeping every chunk for the next allocations; the memory large chunks after the first held goes back to the system, and they are filled afresh |
| `trim()` | everything, and every chunk but the first, to the system at once |
| `dispose()` | every chunk, to the system at once; the arena may not be used again, but disposing of it twice does nothing |

`restore` throws for a mark of another arena, one saved before the last `reset` or `trim`, or one in a scope an earlier
`restore` already ended. An arena is `Disposable`, so `scoped var arena = new Arena()` disposes of it at the end of the
scope. Using a disposed arena throws.

## In a `@:noGc` function

Everything but making an arena is [`@:noGc`](ERRORS.md#e1038-allocation-in-a-nogc-function), so a function that may not allocate on the collector's heap
uses an arena as any other does. It may grow there too. Growing is a system call, and past 256 MiB in all arenas it may bring a
collection, so code with a deadline is given an arena as large as it needs. On Wasm, where a chunk is the collector's memory, growing
allocates.

## What a view may not do

A view reads memory the arena owns, so `ArenaSlice`, `ArenaList` and `BytesView` are `@:borrowedView` and the compiler rejects
([E1037](ERRORS.md#e1037-borrowed-view-escapes)) what would read one after that memory ended:

- keeping it: in a field, a global, an array, map or structure, an enum case, `Dynamic`, or a closure that is not only borrowed;
- reading it after `reset()`, `trim()` or `dispose()` on its arena, in a loop's next round too;
- returning it past the arena's `scoped var` or `defer arena.dispose()`;
- reading it after an `await` that it was made before.

```haxe
var kept = arena.alloc<Int>(4);
arena.reset();
kept.get(0);                // E1037: used after "arena.reset()"
kept = arena.alloc<Int>(4);  // a new view, which may be read
```

To keep what a view reads, copy it (`asView().toBytes()`, or the values into an array). To keep a place in the arena, keep the arena
and the numbers it takes to make the view again.

The compiler does not see an end inside another function (`finish(arena)`), nor which views a `restore` ends. After one of those, a
view reads and writes what was allocated over it since; after a `trim` or `dispose` that gave its chunk back, it throws, until the
arena has grown again and the view reads what is there then. On Wasm it reads what the chunk held. It never reaches memory
outside the arena's chunks. An arena belongs to one thread.

A `reset` that gives overflow back costs a system call per chunk, and each page is made afresh when it is next written.
In a loop, start the arena with the capacity a round needs: the first chunk stays as it is.

`runtime.memory.NativeArena` is the other kind: it allocates C-layout records in native memory, for `RawPtr`s handed to
C, and its `reset` and `dispose` are unchecked ([native memory](NATIVE_MEMORY.md)).
