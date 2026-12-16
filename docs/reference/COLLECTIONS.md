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

## Keyed by value

`HashMap<K, V>` and `Set<T>` compare their keys by value, through `Hashable`: two equal keys are one key, so a struct
works as a key as a `String` or an `Int` does (see [STRUCTURAL_EQUALITY.md](STRUCTURAL_EQUALITY.md)). A class or an
anonymous structure does not conform; its values are compared by identity, which `Map` keys by.

| `HashMap<K, V>` | `Set<T>` |
| --- | --- |
| `set(key, value)`, `get(key)` (null when absent), `exists(key)`, `remove(key)` | `add(value)` (whether it was new), `has(value)`, `remove(value)` |
| `size()`, `clear()`, `keys()`, `values()`, `copy()` | `size()`, `isEmpty()`, `clear()`, `values()`, `copy()`, `Set.of(values)` |

Both iterate in the order entries were added, except that removing one moves the last added into its place.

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

