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

var counts:Map<String, Int> = ["first" => 2, "second" => 4];
var matches = counts.iterator().count(value -> value > 2);
```

## Iteration methods

An array, and an iterator (a built-in one or a structure of `hasNext` and `next`), have these methods. On an iterator
`map` and `filter` are lazy: they answer an iterator that runs the source as it is read. The others run it, to its end
or until they know, so the iterator is spent after them. A collection of its own reaches them through `iterator()`.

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

`Lambda` is Haxe's, in the compatibility package; the standard library does not call it. An array's own `fold` comes
before `Lambda.fold`, as a member comes before a static extension, and takes its arguments in the other order: code
written with `using Lambda` calls `Lambda.fold(values, combine, initial)` instead.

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

Map iteration keeps the existing snapshot behavior: value iteration materializes
the values before entering the body. This change does not replace that snapshot
with a live cursor. Key/value loops retain the existing array/map paths.

Structural iteration works on HashLink, Wasm32 and Wasm GC. Malformed iterator protocols
produce compile errors. A concrete iterator loop and a generic array loop can run without
allocating an iterator adapter.
