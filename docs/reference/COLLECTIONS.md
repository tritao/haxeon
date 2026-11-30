# Collections

`Array` and `Map` are built in. `std.collections` adds what keys and holds values by value, and a sequence that grows at
both ends.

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
works as a key as a `String` or an `Int` does (see [STRUCTURAL_EQUALITY.md](STRUCTURAL_EQUALITY.md)). A class does not
conform; its instances are compared by identity, which `Map` keys by.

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
