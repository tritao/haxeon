# 31. An index write stays inside the array

Date: 2026-12-07

## Status

Accepted. Follows ADR 0030, which recorded index writes past the end as the gap left in its rule.

## Context

A read `values[i]` with `i` outside `0...values.length` throws "Array index out of bounds" on every target. A write
`values[i] = x` does not: on HashLink the JIT's array store calls `hl_array_ensure`, which lengthens the array to `i + 1`;
the AOT backend and both Wasm backends do the same. Every slot between the old length and `i` is then whatever zeroed
storage reads as, so an `Array<String>` written at 3 when it held one element has two null strings, and a struct array two
absent records. That is the hole ADR 0030 closed for `resize(length)`, reached by another door.

How much code relies on it was measured with a HashLink build whose `hl_array_ensure` recorded each call that grew an array,
by the HashLink stack frame that made it, while the compiler compiled itself and while the test driver ran (1324 cases).
Writes that grew the array came from:

- the compiler, at 14 source lines. Most append at exactly `length` to scratch tables reused across functions
  (`IrSsaVariables`' per-block and per-variable columns, `HlSectionWriter`'s type and global homes, `HlSymbolTable`'s
  interface fields, `QueryKind`'s memos). The rest fill sparse tables keyed by an id, past the end
  (`HlRegisterAllocation`'s free slots, `HlRequestKeys`' type keys, `LambdaAlignment`'s groups, `CommentAttachment`'s
  next-syntax table, `QueryKind.recompute`);
- the code the compiler generates for decoding JSON arrays;
- the test driver's result tables, filled as jobs finish;
- test programs that test the growth itself (`array-index-growth`, `array-fused-growth-alias`, `array-growth-wasm`), and a
  few that grow arrays by index as a shortcut.

The measurement saw the HashLink paths only: writes through value-array lanes, and code no test runs (most of the packages),
are not in it. Running the suites on a VM whose writes check found the rest: two tables in the C backend (native symbols by
slot, and the type references cached during a recursive walk), the UI's record of the text-input state it last published,
the Wasm GC typed push, which stored through the growing write, and tests that grew arrays as a shortcut.

## Decision

1. **An index write needs an index inside the array.** `values[i] = x` (and `values[i] += x`, and every compound form)
   requires `0 <= i < values.length`, as a read does; any other `i` throws "Array index out of bounds", and the array is
   left as it was. Writing at `values.length` does not append: `push` does.

2. **Every target checks it the same way.** HashLink's array store checks the index as its load does (`hl_array_check`
   instead of `hl_array_ensure`), and so do the raw `Int` and `Float` stores, the value-array lanes, the stores through an
   `Array<Dynamic>` view, the AOT backend and both Wasm backends.

3. **Growth is always a call.** A table filled at increasing ids appends with `push`; a sparse table keyed by an id grows
   with `resize(id + 1)` (its element type nullable or with a natural default, ADR 0030) before the write; a table filled
   out of order is sized first; a scratch table reused across runs is emptied with `truncate(0)` and filled by `push`, which
   keeps its capacity.

4. **No grace period**, as in ADR 0030.

## Gates

- `tests/programs/array-write-out-of-range.hx`, which replaces the growth tests `array-index-growth` and
  `array-fused-growth-alias`, checks decision 1 on HashLink, both Wasm backends and AOT: a write at a negative index, at the
  length and past it throws for `Int`, `Float`, `String` and struct elements and through an `Array<Dynamic>` view, the
  array and its aliases keeping their length; a compound write whose call empties the array throws.
- The test driver, the self-compile, the package checks and the UI suites pass on a VM whose writes check.

## Consequences

- An index expression never changes an array's length, so an array's length changes only where a call says so.
- A write costs what it did: HashLink's JIT calls `hl_array_check` where it called `hl_array_ensure`, the same call its
  loads make. The other targets compare the index inline, as their reads do.
- Code ported from Haxe that appends with `values[values.length] = x`, or fills a sparse table by index, throws at run
  time. The typer cannot tell, since the index is a run-time value; the error names the write.

## Alternatives considered

- **Allow a write at exactly `length` as an append.** Rejected: `push` is that operation, and with two ways the reader of
  `values[i] = x` must know `i` to know whether the length changes.
- **Let a write past the end grow when the element type has a natural default**, as `resize(length)` may. It would keep
  the sparse tables as they are, but make the meaning of an index write depend on the element type, and still need a
  check for every other type. Rejected for one rule for reads and writes.
- **A compile-time rule.** Rejected: whether `i < length` is a run-time fact.
