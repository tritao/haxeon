# Collections

`Array` and `Map` are built in. `std.collections` adds read-only and partial views of arrays, what keys and holds values by
value, a sequence that grows at both ends, and a map and a queue kept in order.

```haxe
import std.collections.Deque;
import std.collections.Set;

function main():Int {
	var seen = Set.of(["a", "b", "a"]);
	var queue = new Deque<Int>();
	queue.pushBack(1);
	queue.pushBack(2);
	return seen.size() + (queue.popFront() ?? 0); // 3
}
```

## Array capacity and length

Writing `values[values.length]` throws `RuntimeError` with kind `IndexOutOfBounds`. Append with `push`.
`reserve(n)` hints at total capacity without changing the length (Wasm ignores the hint). Use `truncate(n)` to
shorten an array and `resize(n, fill)` to grow it: new slots copy a struct but share a class reference.
Even for shrinking, `resize(n)` requires an element type with a natural default (see [E1035](ERRORS.md#e1035-array-grown-without-a-value)).

## Read-only arrays, maps and spans

`ReadonlyArray<T>`, `Span<T>` and `ReadonlySpan<T>` see an array's elements without copying them, so a hot loop or an
accessor needs no defensive `copy()`. `ReadonlyMap<K, V>` does the same for a map:

```haxe
import std.collections.ReadonlyArray;
import std.collections.ReadonlyMap;
import std.collections.ReadonlySpan;
import std.collections.Span;

class Track {
	final samples:Array<Float> = [1, 2, 3, 4];
	final marks:Map<String, Int> = ["start" => 0, "drop" => 2];

	public function new() {}

	public function view():ReadonlyArray<Float>
		return samples; // the array itself, which the caller cannot write

	public function markers():ReadonlyMap<String, Int>
		return marks; // the map itself, likewise

	public function scale(from:Int, count:Int, factor:Float):Void {
		final part = Span.of(samples, from, count);
		for (index in 0...part.length)
			part[index] *= factor;
	}
}

function sum(values:ReadonlySpan<Float>):Float {
	var total = 0.0;
	for (value in values)
		total += value;
	return total;
}

function main():Int {
	final track = new Track();
	track.scale(1, 2, 10);
	final drop = track.markers()["drop"] ?? -1;
	return sum(track.view().subspan(1, 2)) == 50 && track.view()[drop] == 30 ? 0 : 1;
}
```

| | Made from | Has |
| --- | --- | --- |
| `ReadonlyArray<T>` | an `Array<T>`, implicitly | `Array`'s methods that change nothing, `isEmpty()`, `asSpan()`, `subspan(offset, length)` |
| `ReadonlyMap<K, V>` | a `Map<K, V>`, implicitly | `map[key]`, `get`, `exists`, `size()`, `isEmpty()`, `keys()`, `values()`, `keyArray()`, `valueArray()`, `copy()` and `toString()`, and loops as a `Map` does |
| `Span<T>` | `Span.of(array, ?offset, ?length)` | `length`, `isEmpty()`, `span[i]`, `span[i] = v`, `slice(start, ?length)`, `fill(v)`, `copyFrom(source)`, `toArray()`, and `Array`'s queries (below) |
| `ReadonlySpan<T>` | `ReadonlySpan.of(...)`, `ReadonlySpan.empty()`, or a `Span<T>`, implicitly | what `Span` has, without the writes |

- They are views, not snapshots: a write to the array or map shows in each of them. None converts back to an `Array<T>` or a
  `Map<K, V>`; `copy()` or `toArray()` makes one.
- A `ReadonlyArray` is the array itself, and a `ReadonlyMap` the map, so a lookup through one is the map's own: a check of
  `exists(key)` makes the value present here too. Making one and looking a key up allocate nothing; the first loop over a
  map, through a view or not, makes the one record its loops share.
- A span is a value of an array, an offset and a length. Making, slicing, passing and looping over spans and read-only arrays
  allocates nothing, for elements of any type. (A `--no-inline` build for Wasm copies struct elements, and a span converted
  to a `ReadonlySpan`, to objects.) Calling `iterator()` oneself makes an iterator.
- An index or range outside a span throws `RuntimeError` with kind `IndexOutOfBounds`, as `copyFrom` does for a source
  longer than the span; the two may overlap. A span keeps its bounds when its array grows, and throws for an element that
  a shorter array no longer has.
- The array and the spans have `contains`, `indexOf(value, ?fromIndex)`, `lastIndexOf(value, ?fromIndex)`, `any` (also named `exists`, as on
  an array), `all`, `count`, `find`, `findIndex` and `fold`, which make no array, and `filter` and `map`, which give a new
  `Array`. An index is counted from the span's start.
- `span[i]` of a struct is a copy: change it and store it back.
- `Span` and `ReadonlySpan` are borrowed views ([error E1037](ERRORS.md#e1037-borrowed-view-escapes)): they stay in locals, arguments
  and results. A field keeps the array, and the numbers that say which part of it.
- `runtime.memory.Span<T>` is another type, over [native memory](NATIVE_MEMORY.md).

## Keyed by value

`HashMap<K, V>` and `Set<T>` require `Hashable` keys. A struct that implements `Hashable` works as a key by value
in these collections and in `Map<K, V>`. A class or anonymous structure cannot conform; `Map` accepts those keys
and compares them by identity (see [STRUCTURAL_EQUALITY.md](STRUCTURAL_EQUALITY.md)). For `Float` keys,
all NaNs identify one entry even though `NaN != NaN`.

| `HashMap<K, V>` | `Set<T>` |
| --- | --- |
| `set(key, value)`, `get(key)` (null when absent), `exists(key)`, `remove(key)` | `add(value)` (whether it was new), `has(value)`, `remove(value)` |
| `size()`, `clear()`, `keys()`, `values()`, `copy()` | `size()`, `isEmpty()`, `clear()`, `values()`, `copy()`, `Set.of(values)` |

Removal preserves the insertion order of the remaining entries. Removing and adding a key again puts it last.
`HashMap.keys()`, `HashMap.values()` and `Set.values()` return new arrays. A loop over a set takes a snapshot,
unlike a [loop over a built-in map](ITERATION.md#map-iteration).

## Both ends

`Deque<T>` adds and removes at either end in constant time, so it serves as a queue (`pushBack`, `popFront`) or a stack
(`pushBack`, `popBack`): `pushFront`, `pushBack`, `popFront` and `popBack` (null when empty), `first()` and `last()`,
`get(index)` from the front (outside the deque, it throws), `length`, `isEmpty()` and `clear()`. `for (value in deque)`
goes from front to back, over the values as they are when the loop starts.

## In order

`SortedMap<K, V>` keeps its keys in their order (`Comparable`, see [STRUCTURAL_EQUALITY.md](STRUCTURAL_EQUALITY.md)):
`set`, `get`, `exists`, `remove`, `size`, `isEmpty`, `clear`, `first()` and `last()` (the least and greatest key),
`floor(key)` and `ceiling(key)` (the nearest key at or below, at or above one that may be absent), `keys()` and `values()`
from the least key up, and `for (key => value in map)` in that order. The keys are held sorted in an array: a lookup is
O(log n), and adding or removing a key moves those after it.

`PriorityQueue<T>` takes the least value out first: `push`, `pop()` (null when empty), `peek()`, `length`, `isEmpty()` and
`clear()`, each O(log n) or better. Equal values come out in no particular order; to take the greatest first, give the
values a type whose order is reversed.

