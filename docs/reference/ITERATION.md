# Iteration

`Iterator<T>` is a structural contract with `hasNext():Bool` and `next():T`.
`Iterable<T>` is a structural contract with `iterator():Iterator<T>`.
Classes do not need an `implements` declaration. Inherited methods and
function-valued fields qualify, as do anonymous objects with callable fields.
The methods must accept no arguments; `next()` must return a value.

A single-value `for` loop accepts arrays, maps, ranges, user iterables, and
user iterators. A user iterable's `iterator()` is called once. The source
expression is evaluated once, including for comprehensions. Array and map
comprehensions support the same single-value iteration protocol.

```haxe
function total(values:Iterable<Int>):Int {
    var result = 0;
    for (value in values)
        result += value;
    return result;
}

function main():Int {
    var counts:Map<String, Int> = ["first" => 2, "second" => 4];
    var matches = counts.iterator().count(value -> value > 2);
    return total([2, 4]) == 6 && matches == 1 ? 0 : 1;
}
```

## Iteration methods

An array, and an iterator (a built-in one or a structure of `hasNext` and `next`), have these methods. On an iterator
`map` and `filter` are lazy: they answer an iterator that runs the source as it is read. The others consume the source
to its end or until they know the answer: `find`, `any` and `all` can leave items unread.

| Call | Answers | On |
| --- | --- | --- |
| `values.map(transform)`, `values.filter(test)` | the transformed or accepted values: a new array, or a lazy iterator | both |
| `values.fold(initial, combine)` | `combine` applied to each value and the result so far, from `initial` | both |
| `values.any(test)`, `values.all(test)` | whether `test` accepts some value, or every one (`all` of none is true) | both |
| `values.count(test)` | how many values `test` accepts | both |
| `values.find(test)` | the first value `test` accepts, or null | both |
| `values.findIndex(test)` | the index of the first element `test` accepts, or -1 | arrays |
| `values.flatMap(transform)` | the arrays `transform` gives, joined in order | arrays |
| `values.toArray()` | the values left, in order | iterators |

```haxe
function main():Int {
    var values = [3, 1, 4, 1, 5, 9];
    var bigTotal = values.iterator().filter(value -> value > 2).fold(0, (sum, value) -> sum + value);
    return bigTotal == 21 && values.any(value -> value == 9) && values.find(value -> value > 3) == 4 ? 0 : 1;
}
```

An array's own `fold` takes precedence over `using Lambda`. Both argument orders change:
`values.fold(initial, (acc, item) -> ...)` versus `Lambda.fold(values, (item, acc) -> ..., initial)`.

## Map iteration

Direct loops and comprehensions over a built-in `Map` walk entries in insertion order without copying the values.
This includes `for (key => value in map)` and loops directly over `map.keys()`, `map.values()` or `map.iterator()`.
They see each value when they reach it, skip removed entries, ignore additions (including reinsertions) and stop
on `clear()`. Use `map.keyArray()` or `map.valueArray()` for a snapshot. Saving the iterator returned by
`keys()` or `values()` before the loop also takes a snapshot.

## Representation and allocation

Concrete user-object loops use ordinary typed calls. Arrays retain indexed
loops, and ranges retain counted loops. Generic iterable parameters specialize
on the concrete collection representation, in addition to the element type,
so a generic helper over an array does not allocate an iterator or a protocol
adapter. Parameters that are reassigned or flow into inferred local storage retain the
structural contract instead of being narrowed by specialization. The storage
check is conservative, including read-only aliases.

An erased contract, such as a non-generic `Iterable<Int>` parameter or a stored
`Iterator<Int>` field, is represented by a record of callable fields. Converting
a concrete collection to that contract allocates an adapter record and captured
callables once at the conversion boundary. Calling its `iterator()` can produce
an iterator adapter as well. These allocations are not repeated for each element.
A user-defined `iterator()` may allocate its own iterator independently.

Structural iteration works on HashLink, Wasm32 and Wasm GC. Malformed iterator protocols
produce compile errors. A concrete iterator loop and a generic array loop can run without
allocating an iterator adapter.
