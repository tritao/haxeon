# 29. A loop over a map walks its entries in place

Date: 2026-12-06

## Status

Accepted. The first draft made adding a key during a loop an error; the user chose instead the walk record below, after
comparing it with other languages' rules and with numbering every entry.

## Context

Every loop over a map copies the map first. `for (key in map.keys())`, `for (value in map)` and
`for (key => value in map)` lower to a call that returns a new array of the keys (`IrGenerator.lowerMapKeys`; HashLink's
`_MNAME(keys)`, Wasm's key projection), and the loop indexes that array. On HashLink the copy is two objects, the array
and its storage, made even for an empty map. The standard library documents the copy as the meaning: `keys()` gives "the
keys, as they were when it was called", so a body may add and remove keys while it loops.

The cost is paid where [ADR 0011](0011-frames-cost-what-changed.md) says a frame should cost what changed. In the UI's
host-idle scenario, a frame that changes one style binding made 51 allocations; 14 of them were the accessibility
projection's seven loops over change sets, most of them empty. That code now uses `IdSet`, a set walked by index, but
the same shape is in every program: the compiler, the UI and the standard library hold about 780 loops over maps.

The two runtimes already keep entries densely:

- HashLink's maps (`maps.h`) keep entries in insertion order. A removal leaves a tombstone in place, and the storage is
  compacted only when an insertion finds no room (`make_room`).
- Wasm's maps (`WasmGcMaps`, and wasm32's `WasmLinearMaps`) keep their entries dense, but a removal moves the last
  entry into the removed one's place. After a removal, a Wasm loop visits keys in another order than a HashLink loop,
  which is a parity gap of its own.

So a loop can walk the entries where they are, without a copy, if what a body may do while it walks is defined.

## Decision

1. **A `for` loop over a map walks its entries in place, in insertion order.** `for (key in map.keys())`,
   `for (value in map)`, `for (key => value in map)` and comprehensions over a map are lowered to the walk, without an
   iterator object or a copy. `keys()`, `iterator()` and `keyValueIterator()` taken as values stay copies: a stored
   iterator may outlive the loop by any length of time, and a walk held that long would keep every record below alive.
   A map passed where an `Iterable` is expected is iterated through `iterator()`, so a loop over that parameter walks a
   copy. A body specialized for the map it was given keeps that: its loop over the parameter reads `valueArray()`. A map
   passed for a `KeyValueIterable` is not specialized, as there is no copy of both keys and values to read.

2. **The body may change the map in any way, and the loop never fails.**
   - Setting a key already present changes its value in place. The loop sees the new value if it has not yet reached
     the key.
   - Removing a key the loop has not yet reached means the loop never visits it. Removing the current key is the common
     "remove what matches" loop.
   - A key added during the loop is not visited: the loop visits the positions up to the end the map had when it began,
     and new keys go after it. A loop that adds while it walks therefore always ends. A key removed and added again is a
     new key.
   - `clear()` ends the loop.

   This is JavaScript's `Map` rule except for added keys, which JavaScript visits; Java's `HashMap` and Python's `dict`
   throw on any change, C# and Ruby on an addition.

3. **Removal never moves an entry, on every map.** A removed entry stays as a tombstone, on HashLink, both Wasm
   backends, the IR interpreter and the standard library's `HashMap` and `ObjectMap`. Only a compaction, when an insertion
   finds no room, or a clear moves entries. No removal gives back a tombstone at the end at once: a key added after it
   would then land below a running loop's end and be visited. A tombstone keeps nothing alive: its key and value slots
   are cleared. The standard library's maps clear a slot of any element type with the stdlib-only primitive
   `__array_clear_slot(array, index)`, which stores the element type's zero, or clears the element of a value array, since
   a struct has no zero value to store.

4. **A walk record says where entries moved.** It is one runtime type, the same for every map: each runtime implements
   it once, with the operations `__walk_new`, `moved`, `drop`, `cleared`, `translate` and `successor`. The runtime's maps
   use it directly, and the standard library's own maps through `std.collections.MapWalkRecord`. A map has one field for
   it, null until the first loop over the map takes a record. When the map moves its entries while it has a record, it writes into that record the positions it dropped,
   in increasing order (none for a clear, which drops every position), links a new record as its successor, and takes the
   successor as its own. A compaction that drops no position records nothing. A copy of a map starts with no record.

5. **The loop is a counter over positions.** It takes the map's record and the end of its entries once. Each step asks
   the map for the next live position before the end; the map answers −2 when its record is no longer the loop's. The
   loop then translates its position and its end through its record (each minus the dropped positions below it), moves
   to the successor, and asks again. Those two steps are the same runtime operations for every map. A loop allocates nothing; a map allocates one record for its first loop and one at
   each later move. Threads that only read a map may loop over it at once, first loops included: two first loops can
   each take a record, and the map keeps one. The standard library's maps answer −2 only for a record that recorded a
   move, so a loop holding the record the map did not keep, which never records one, still walks the positions as they
   are (`walkHolds`). HashLink's native maps (`maps.h`) still compare the records alone.

6. **`keyArray()` and `valueArray()` are the public explicit copies**, for code that wants a snapshot.

## Gates

- **The rule, on every target.** Targeted programs, run on HashLink, both Wasm backends and the AOT backend with
  identical output: setting, removing the current key, removing a key not yet reached, adding (with compactions during
  the loop), clearing, nested loops over one map, a loop that ends early by `break`, `return` or a throw and then one
  more, and a removal of the last entry followed by an addition.
- **A model check.** Random operation sequences against a loop over a copy that skips keys removed since and stops at a
  clear.
- **What existing code does.** The compiler's test driver, the Wasm parity run, the UI suites and the explorer soak.
- **Self-compile.** It stays byte-identical. Its main-thread instructions and allocations are measured, and any metric
  that rises needs a reason: a walk calls a native per entry where the copy called one per loop.
- **Allocations.** The host-idle budgets fall by the loops they no longer copy, and the soak's fixed cost per frame is
  remeasured.

## Consequences

- A loop over a map allocates nothing, so the change sets of incremental code can be maps again where a map is the
  natural structure.
- A key removed before the loop reaches it is not visited, where the copy visited it. A body that looks the key up gets
  null either way; one that only uses the key changes meaning, which the targeted programs and the suites check. This
  differs from Haxe, where a loop over a map copies, and is documented as a Haxeon rule.
- A map that was looped over keeps one small record, and makes one more at each compaction.
- HashLink and Wasm visit keys in the same order after removals.

## Alternatives considered

- **Keep the copy, and use other structures in hot code.** The UI already does this where it measured a cost (`IdSet`).
  It leaves the cost in every other program.
- **Walk in place only where the compiler proves the body does not change the map.** Nearly every body calls something,
  so a sound proof keeps nearly every copy; an unsound one changes meaning silently.
- **An error when the body adds a key or clears.** The first draft. Compiler code that adds while it loops failed at
  once, and every such site would need a copy or another structure; it trades one hidden cost for site-by-site rewrites.
- **Number every entry by insertion.** Each entry keeps a 64-bit insertion number and a loop resumes by binary search
  after a move. Simpler code, but eight bytes on every entry of every map, looped over or not.
- **Copy on write, as Swift does.** The loop shares the storage and a write during it copies the whole map. Without
  reference counts a map cannot tell that a loop has ended, so every write after any loop would copy.
- **Resume from the last key visited.** One counter, and a lookup of the last key after a move. It fails when the body
  removes the current key and then adds keys, which compacts it away.

## Implementation

1. All maps on tombstones, with compaction on insertion and no give-back at the end.
2. The walk record, once per runtime: HashLink's `maps.c` (used by `maps.h`), the runtime's `__walk_*` natives, both
   Wasm backends and the IR interpreter; the maps' walk operations on it, and `HashMap` and `ObjectMap` through
   `MapWalkRecord`.
3. The generator lowers map loops to the walk; `keyArray()`/`valueArray()` are public.
4. The gates above, then lower the budgets.
