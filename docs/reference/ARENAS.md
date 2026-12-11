# Arenas

`std.memory.Arena` hands out scratch memory by moving a position: bytes, 32-bit integers and 64-bit floats, given back
all at once rather than one by one. An allocation makes no object, so a loop that allocates from an arena and resets it
allocates nothing from the collector, does not move the next collection nearer, and adds nothing to its pauses. The
arena is the same on HashLink, C, wasm32 and Wasm GC.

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
| `usedBytes()`, `capacityBytes()` | the bytes allocated (with alignment padding) and the bytes the chunks hold |

The views are structs: a chunk, an offset and a length. Held in locals and passed to calls, they are not allocated; put
in an array, captured by a closure or converted to `Dynamic`, a view is boxed as any struct is. `ArenaBytes` reads and
writes as `Bytes` do (`get`, `set`, `getInt32`, `setInt32`, `getDouble`, `setDouble`, `fill`, `blit`, `view` for part of
it, `toBytes` for a copy); `ArenaInts` and `ArenaFloats` read and write by index as an array does (`get`, `set`, `fill`,
`length`). A position or index outside a view throws, even where its chunk goes on.

Memory comes from chunks of `Bytes`, which hold no pointers, so the collector never scans them. Each new chunk is twice
the last, up to 4 MiB, and an allocation larger than the next chunk gets one of its own size. A chunk's memory is zero
when it is made; memory used again keeps what was written there last.

## Giving memory back

| Method | Gives back |
| --- | --- |
| `save()`, `restore(mark)` | everything allocated after the mark; marks nest, and restoring an outer one ends the inner |
| `reset()` | everything, keeping every chunk for the next allocations |
| `trim()` | everything, and every chunk but the first |
| `dispose()` | every chunk; the arena may not be used again, but disposing of it twice does nothing |

`restore` throws for a mark of another arena, one saved before the last `reset` or `trim`, or one in a scope an earlier
`restore` already ended. An arena is `Disposable`, so `scoped var arena = new Arena()` disposes of it at the end of the
scope. Using a disposed arena throws.

## What a view may not do

A view is not tied to the scope it was allocated in. After the `restore` or `reset` that ends that scope, it reads and
writes what was allocated over it since; after `dispose`, it keeps its chunk alive until the view goes. It never reaches
memory outside its own chunk, which is why `dispose` leaves the chunks to the collector instead of freeing them. An
arena belongs to one thread.

`runtime.memory.NativeArena` is the other kind: it allocates C-layout records in native memory, for `RawPtr`s handed to
C, and its `reset` and `dispose` are unchecked ([native memory](NATIVE_MEMORY.md)).
