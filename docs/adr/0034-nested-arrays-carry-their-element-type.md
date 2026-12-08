# 34. A nested array's storage records its element's element type

Date: 2026-12-08

## Status

Accepted.

## Context

An array's storage records its element type: `varray.at` on HashLink, the wrapper's element-type field on wasm32 and Wasm
GC. Storage made for dynamic values (`Array<Dynamic>`, erased generic code, JSON) takes its element type on the first
concrete view (`__array_check_cast`, `realtime_array_retype`), so until then only `Array<Dynamic>` views exist and they read
through the current element type.

For an array of arrays that record says only "array": the outer storage of an `Array<Array<Int>>` cannot tell an inner
`Array<Int>` from an inner array still holding dynamic storage. Retyping the outer array therefore cannot retype the arrays
it holds, and a write through an `Array<Dynamic>` view of it can store any array. So every read of an element whose type is
itself a concrete array goes through `__array_check_cast` (`IrGenerator.elementGet`, `IrGenericOwnerErasure.convert`), which
retypes an inner array still on dynamic storage and rejects one of another element type. Without it a read could take an
`Int` out of storage that holds boxes.

The check is paid on every such read, in every program, and the compiler reads nested arrays on hot paths (IR position
chunks, per-block tables). In a self-compile `__array_check_cast` and the `hl_same_type` it calls take about 1.5% of
main-thread instructions, and the calls around them more.

## Decision

1. **Storage of arrays records the arrays' element type, recursively.** The storage element type of an `Array<Array<T>>`
   is "array of T", not "array". On HashLink the runtime (`__array_type_of`) interns one `HARRAY` descriptor per element
   type, with that type in `tparam`, and its storage comparison compares it; the fork is unchanged. A type value of an
   array of arrays lowers to that descriptor, asked for once and kept in a global, so the typed allocation the compiler
   already makes (`__array_alloc_typed_ref`) and the boundary casts receive it. On wasm32 and Wasm GC the element-type
   field already held a type id per full type, `Array(I32)` apart from `Array(Bytes)`, so it records the nested type
   without change. An `Array<Array<Dynamic>>` keeps storage that holds arrays of any element type, as before.
2. **Retyping goes all the way down.** The first concrete view of dynamic storage retypes the arrays it holds to the
   element type the view names, checking every element before any storage is replaced, as today's single level does. An
   array that cannot be retyped fails the outer cast, not a later read. Only dynamic storage is retyped: the storage of an
   `Array<Array<Dynamic>>` is a concrete view's, whose typed writes store any array unchecked, so it is never taken for
   arrays of one element type.
3. **Writes keep the record true.** A write through an `Array<Dynamic>` view of storage whose elements are arrays checks the
   stored array's storage type against the recorded one, retyping an array still on dynamic storage (which only dynamic
   views can see, so no typed view of it changes).
4. **Reads are trusted.** With 1-3 in place on a target, a read of a nested array is a plain read: the per-read
   `__array_check_cast` goes away for that target.
5. **The checks that remain stay as they are.** A concrete cast from `Dynamic` still compares storage; once reads are
   plain, those comparisons are 0.09% of a self-compile's instructions, so the runtime's and the module's primitive
   descriptors were not merged to make them pointer comparisons.

## Consequences

- A mismatched inner array is reported at the outer cast or at the write that stores it, which is earlier than before and
  still a catchable "Array element type mismatch". Stock Haxe has no check at all, so no Haxe program changes behavior
  unless it relied on reading an array it could not have read safely.
- Arrays of arrays viewed across `Dynamic` must match exactly, as arrays of any other element do: `Array<Array<Int>>`
  storage cannot be cast to `Array<Array<Dynamic>>` or back. Wasm already behaved so; on HashLink the cast passed before
  and reads were checked.
- Dropping the read check on HashLink cut a self-compile's main-thread instructions by 1.9%.
- Retyping an outer array costs a walk over its nested arrays once, at the boundary from `Dynamic`, instead of a check on
  every later read. JSON decoded straight into `Array<Array<T>>` is the case that pays it.
- The runtime's `arrays.c`, HashLink and C lowering of type values, and both Wasm array runtimes change; the fork does not.
- The compiler's own output changes once its reads lose the check, so the byte-identical self-compile oracle is replaced for
  that commit by the fixed point (the new compiler compiling itself twice gives identical output).

## Steps

1. Characterization tests on HashLink, wasm32 and Wasm GC: JSON into `Array<Array<Int>>`, writes of a mismatched or
   dynamic array through an `Array<Dynamic>` view of nested storage, aliasing of one inner array by two outers, three
   levels of nesting.
2. HashLink and the C backend: interned nested descriptors, deep retype, checked view writes; then drop the read check
   (`TargetProfile.typedNestedArrayStorage`). Measure the self-compile.
3. wasm32 and Wasm GC: deep retype and checked view writes (on Wasm GC through one test-and-adopt function pair per
   element type, made innermost first); then drop the read check for Wasm, whose two targets share one profile.
