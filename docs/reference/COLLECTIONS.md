# Collections

`Array` and `Map` are built in. `std.collections` adds what keys and holds values by value, a sequence that grows at both
ends, and a map and a queue kept in order.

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

