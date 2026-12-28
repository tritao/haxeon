# Arenas

`std.memory.Arena` hands out scratch memory by moving a position: bytes, 32-bit integers, 64-bit floats and flat
structs, given back all at once rather than one by one. Growing the arena allocates chunks. Once it has enough
space, a loop can reuse those chunks with `reset()` without allocating a new object per view.
The arena is the same on HashLink, C, wasm32 and Wasm GC.

```haxe
import std.memory.Arena;

function smooth(arena:Arena, samples:Array<Float>):Float {
	var mark = arena.save();
	defer arena.restore(mark);
	var window = arena.allocFloats(samples.length);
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
| `allocBytes(byteLength, align)` | an `ArenaBytes` of `byteLength` bytes, starting a multiple of `align` bytes into its chunk (a power of two up to 4096, 8 unless given) |
| `allocInts(count)` | an `ArenaInts` of `count` 32-bit integers |
| `allocFloats(count)` | an `ArenaFloats` of `count` 64-bit floats |
| `alloc<T>(count)` | an `ArenaSlice<T>` of `count` values of the flat type `T`, each `Bytes.sizeOf<T>()` bytes, aligned to `Bytes.alignOf<T>()` |
| `usedBytes()`, `capacityBytes()` | the bytes allocated (with alignment padding) and the bytes the chunks hold |

The views are struct values: a chunk, an offset and a length. Copying a view, including into a typed array, copies
those fields, not the bytes. Converting a view to `Dynamic` boxes it. `ArenaBytes` reads and
writes as `Bytes` do (`get`, `set`, `getInt32`, `setInt32`, `getDouble`, `setDouble`, `fill`, `blit`, `view` for part of
it, `toBytes` for a copy); `ArenaInts` and `ArenaFloats` read and write by index as an array does (`get`, `set`, `fill`,
`length`). A position or index outside a view throws, even where its chunk goes on.

Memory comes from chunks of `Bytes`, which hold no pointers, so the collector never scans them. Each new chunk is twice
the last, up to 4 MiB, and an allocation larger than the next chunk gets one of its own size. A chunk's memory is zero
when it is made; memory used again keeps what was written there last, or is zero after a `reset`.

On native targets a chunk of 64 KiB or more is memory of the system's (`mmap`, `VirtualAlloc`), outside the collector's
heap, and goes back to the system as soon as the arena gives it up, without a collection. Arenas dropped without
`dispose` keep theirs until a collection; once such chunks pass 256 MiB, the next one brings it.

## Flat structs

`Arena.alloc<T:Portable>` requires a target-independent layout. `Flat` alone is not enough: a raw pointer is
flat but not portable. The `Bytes` operations underlying the slice also need a supported representation:
fixed-width numbers, `Bool`, abstracts over them or non-generic structs made of these, nested structs included.
The layout follows `sizeof` and `offsetof`.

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
| `ArenaSlice<T>` | `length`, `get(index)`, `set(index, value)`, `slice(start, length)` for part of it, `clear()` to zero it |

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
| `trim()` | everything, and every chunk but the first, large ones to the system at once |
| `dispose()` | every chunk, large ones to the system at once; the arena may not be used again, but disposing of it twice does nothing |

`restore` throws for a mark of another arena, one saved before the last `reset` or `trim`, or one in a scope an earlier
`restore` already ended. An arena is `Disposable`, so `scoped var arena = new Arena()` disposes of it at the end of the
scope. Using a disposed arena throws.

## What a view may not do

A view is not tied to the scope it was allocated in. After the `restore` or `reset` that ends that scope, it reads and
writes what was allocated over it since; after a `trim` or `dispose` that gave its chunk back, it reads what it held (a
small chunk stays until the view goes) or throws (a large one is gone). It never reaches memory outside its own chunk. An
arena belongs to one thread.

A `reset` that gives overflow back costs a system call per chunk, and each page is made afresh when it is next written.
In a loop, start the arena with the capacity a round needs: the first chunk stays as it is.

`runtime.memory.NativeArena` is the other kind: it allocates C-layout records in native memory, for `RawPtr`s handed to
C, and its `reset` and `dispose` are unchecked ([native memory](NATIVE_MEMORY.md)).
