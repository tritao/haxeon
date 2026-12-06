# 29. A loop over a map walks its entries in place

Date: 2026-12-06

## Status

Proposed. It changes what a loop over a map sees when its body changes the map, so it needs the user's decision before
any code; it touches the IR generator, both backends' map runtimes and the standard library's map documentation.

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
- Wasm's maps (`WasmGcMaps`) keep dense key and value arrays, but a removal moves the last entry into the removed one's
  place. After a removal, a Wasm loop visits keys in another order than a HashLink loop, which is a parity gap of its
  own.

So a loop can walk the entries where they are, without a copy, if what a body may do while it walks is defined.

## Decision

1. **A loop over a map walks its entries in place, in insertion order.** It visits each entry position from the first
   to the end the map had when the loop began, skipping removed ones. `keys()`, `iterator()` and `keyValueIterator()`
   taken as values walk the same way; a `for` loop over them is lowered without the iterator object.

2. **While a loop walks a map, its body may set and remove keys, and may not add one.**
   - Setting a key already present changes its value in place. The loop sees the new value if it has not yet reached
     the key.
   - Removing a key the loop has not yet reached means the loop never visits it. Removing the current key is the common
     "remove what matches" loop, and it is allowed.
   - Adding a key the map did not hold, directly or through a call, ends the loop with an error at its next step: "map
     changed shape during a loop over it". The map counts insertions of new keys, and the loop compares the count each
     step. `clear()` counts as a change of shape as well.

   Adding is the one change that can compact or grow the storage, which would move the positions the loop walks.

3. **Changing a map's keys while looping is written as a copy.** A loop that adds while it walks makes the copy it used
   to get implicitly, and shows the cost where it is paid: `for (key in map.keyArray())`. `keyArray()` and
   `valueArray()` become public and documented for this.

4. **Removal never moves an entry, on every target.** Wasm maps change to HashLink's layout: a removed entry stays as a
   tombstone, and an insertion with no room left compacts or grows. Both targets then visit keys in the same order, after
   any sequence of changes, and parity covers loop order.

5. **The walk is a pair of runtime operations, not a copy.** One gives the next live entry position at or after a given
   one, below an end (−1 when none is left); the other reads the key or value at a position. The generator emits the
   loop as a counter over positions, with the end and the shape count read once at the start. The AOT backend inlines
   both operations; HashLink calls them as natives.

## Gates

- **The rule, on both targets.** Targeted programs, run on HashLink and Wasm with identical output:
  - setting during a loop;
  - removing the current key;
  - removing a key not yet reached;
  - adding during a loop, which ends with the error;
  - clearing during a loop;
  - nested loops over one map;
  - a loop that ends early by `break`, `return` or a throw, then one more.
- **What existing code does.** The compiler's test driver, the Wasm parity run, the UI suites and the explorer soak.
  Every site the new error stops gets the explicit copy, or a structure that does not add while it walks (as the
  projection's `IdSet` did), each judged on its own.
- **Self-compile.** It stays byte-identical. Its main-thread instructions and allocations are measured, and any metric
  that rises needs a reason: a walk calls a native per entry where the copy called one per loop.
- **Allocations.** The host-idle budgets fall by the loops they no longer copy, and the soak's fixed cost per frame is
  remeasured.

## Consequences

- A loop over a map allocates nothing, so the change sets of incremental code can be maps again where a map is the
  natural structure.
- Code that adds to a map while looping over it fails loudly where it used to work, and is rewritten with an explicit
  copy. The behaviour differs from Haxe's, where a loop over a map copies, and is documented as a Haxeon rule.
- A key removed before the loop reaches it is not visited, where the copy visited it. A body that looks the key up gets
  null either way; one that only uses the key changes meaning, which the targeted programs and the suites check.
- HashLink and Wasm visit keys in the same order after removals.

## Alternatives considered

- **Keep the copy, and use other structures in hot code.** The UI already does this where it measured a cost (`IdSet`).
  It leaves the cost in every other program, and the meaning that requires the copy stays the default.
- **Walk in place only where the compiler proves the body does not change the map.** Nearly every body calls something,
  so a sound proof keeps nearly every copy; an unsound one changes meaning silently.
- **Allow adding while a walk is open, by deferring compaction.** The map would track open walks. A loop left by `break`
  or a throw must close its walk, which needs a cleanup region per loop, and entering one allocates on HashLink. The
  rule would also have to say whether added keys are visited.
- **Check the shape and throw on any change, as Java's iterators do.** This forbids "remove what matches", the most common
  change made while looping, which the tombstone layout supports at no cost.

## Implementation

1. Wasm maps on tombstones, with compaction on insertion, and loop order added to the parity programs.
2. The walk operations, plus the shape count on both runtimes and the AOT backend.
3. The generator lowers map loops to the walk, and `keyArray()`/`valueArray()` become public with the copy's
   documentation.
4. Run the suites, rewrite each site the error stops, then lower the budgets.
