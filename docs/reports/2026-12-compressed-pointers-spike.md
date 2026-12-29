# 32-bit type ids and compressed references: what they save, and what they take

**Decision.** No-go for 32-bit `hl_type` ids on their own: they save 2.9% of the compile server's live data. No-go for full
compression now: ids and references together save about 18% there and a third of the tree benchmarks', for a new object layout in
the collector, both JITs, the C backend and the native ABI. If it is taken up, the first step is a reserved heap range with
today's layouts, not the ids.

This extends the [probe of compressed links](2026-12-pointer-compression.md), which measured speed on two node shapes, with what
real heaps would save.

## 1. What it saves

A throwaway patch to the heap census (HashLink `ecf231a0`, not committed) walked every live block after a mark and computed the
size it would have in each layout: fields packed in declared order, rounded to the allocator's size classes.

- **Ids**: the type word, an array header's element type and `hl.Type` fields take 4 bytes.
- **Ids and references**: so do references to objects, enums, arrays, closures, virtuals and boxes. `Bytes`, abstracts,
  `Ref` and code pointers stay 8 bytes, as they may point outside the heap.
- **And `Bytes`**: `Bytes` fields too, which needs every buffer they name to be in the heap.

| Live heap | Now | Ids | Ids and references | And `Bytes` |
|---|---:|---:|---:|---:|
| Compile server, self-compile, after a no-op | 849.9 MiB | 825.2 (-2.9%) | 699.1 (-17.7%) | 691.5 (-18.6%) |
| Same, at the end of the cold build | 1,493.0 MiB | 1,465.0 (-1.9%) | 1,292.3 (-13.4%) | 1,283.0 (-14.1%) |
| binarytrees 18, largest | 32.0 MiB | 32.0 (0%) | 21.3 (-33.3%) | 21.3 |
| merkletrees 16, largest | 22.3 MiB | 17.8 (-20.0%) | 13.4 (-40.0%) | 13.4 |

Ids do nothing for most objects because 4 bytes saved in a block of 24 are lost again to 8-byte size classes. Of the compile
server's 849.9 MiB:

| Blocks | Count | Now, MiB | Ids | Ids and references |
|---|---:|---:|---:|---:|
| Array storage | 1,460,017 | 311.6 | 308.6 | 232.0 |
| Bytes and other untyped pointer-free blocks | 1,242,636 | 289.0 | 289.0 | 289.0 |
| Objects | 3,588,773 | 171.0 | 165.0 | 117.1 |
| Array headers | 1,607,491 | 49.1 | 36.8 | 36.8 |
| Raw, abstract and other | 287,295 | 14.8 | 14.8 | 14.8 |
| Enums | 459,352 | 12.4 | 9.3 | 7.6 |
| Boxes | 129,576 | 2.0 | 1.7 | 1.7 |

A third of that heap holds no references at all, which bounds the gain.

**Estimates from these.** None of the figures below was measured.

| Program | Ids | Ids and references |
|---|---|---|
| Compile server at 740 MiB live (idle, [bodies evicted](../design/SERVER_MEMORY.md)) | about 20 to 25 MiB | about 130 to 150 MiB |
| Its resident set, 977 MiB in the same state | about 950 MiB | about 830 to 850 MiB |
| binarytrees 18, peak 67 MiB | none | about 56 MiB |
| merkletrees 16, peak 57 to 69 MiB | 4 to 5 MiB less | about 9 MiB less |
| Compile server building Materia, 3.73 GB live ([census of November](2026-11-compiler-memory.md)) | about 0.1 GB | about 0.5 to 0.7 GB |

- The peaks fall by less than the live data: the garbage allowed between collections (32 MiB for a small heap) stays.
- The compile server's 196 MiB outside the collector's pages does not change.
- Materia's row applies the self-compile's percentages to an old census. The Materia editor itself was not measured.

**Range.** The Materia compile server mapped 6.1 GB of pages and peaked at 9.2 GB in that census. A 4 GiB range cannot hold it,
so references must be scaled by 8, for 32 GiB. Blocks are already aligned to 8 bytes on 64-bit targets.

**Speed.** Not measured on programs. In the probe, scaled references took 14 to 16% more instructions and caused fewer cache
misses, for build and visit times from 3% to 20% lower and trace times from 15% lower to 9% higher.

## 2. What would change

| Part | Work |
|---|---|
| `gc.c`, `allocator.c` | Pages come from separate `mmap` calls at a hint address. All must come from one reserved range, reused within it, with a policy for a full or refused range: there is no fallback once a compressed reference is stored |
| Tracing (`gc.c`, `gc_young.c`, `gc_concurrent.c`, `gc_move.c`, `gc_cards.c`, `gc_census.c`) | `mark_bits` has a bit per 8-byte word and the marker loads a whole pointer for each. It needs a bit per 4-byte slot and to know a slot's width, in full, young, concurrent and moving collections alike. Stacks and registers keep full pointers, so generated code must never hold only the compressed form at a safepoint |
| `gc_write.h` | Reference stores write 4 bytes; the concurrent barrier decodes the old value first. Bulk copies need the element width |
| `hl.h`, `std/*.c` | Every header changes: `vdynamic`, `varray`, `vclosure`, `venum`, `vvirtual`, `vdynobj`, `vstring` and the maps. About 410 lines of the runtime and JIT mention `->t`; some are field or metadata types, so that is an upper bound, but each needs reading |
| JIT (`jit_emit.c`, `jit_x86_64.c`, `jit_aarch64.c`) | Field, array, enum and closure access, virtual calls, casts, inline allocation and type tests load or store the affected words. About 90 lines use the word size directly. Two back ends, and a register or a constant for the base |
| C backend (`CTypes.hx`, `CFunctionLower.hx`, `CImage.hx`, `hlc.h`) | Struct fields become 32-bit with encode and decode helpers. The startup check of C offsets against the runtime's stays the safety net |
| Native code | 546 `@:hlNative` declarations in 100 files, and 36 native source files that use runtime types. Arguments and results stay full pointers. Code that reads fields of `varray`, `vstring` or an object, or takes a slot's address, must use accessors and be rebuilt: libraries built before would corrupt memory, so the loader must refuse them by version |

Three things do not fit the scheme as they are:

- **References to memory outside the heap.** Constant strings live in the module's memory, and bound-method and static closures
  in `hl_malloc` blocks (`std/obj.c`, `jit_emit.c`). Fields hold pointers to both. They must move into the range.
- **A virtual's slots** hold the addresses of fields inside another object. Compressed fields are 4-byte aligned, so a
  reference scaled by 8 cannot name them; slots need the full pointer or an offset from the object.
- **References to references** (`Ref`, `OSetref`) must know whether the slot is 4 or 8 bytes. A stack slot and a field differ.

Ids alone need a table from id to `hl_type`, filled as modules and patches load, and an extra load wherever code reads the type.
That is most of the header, JIT, C backend and ABI work above, without the collector's.

Wasm already has 32-bit pointers and gains nothing.

## 3. Recommendation

**No-go for ids first.** They cost most of the ABI break and save 25 MiB of 850. Followed by references later, they would also
break every native library twice.

**No-go for full compression now.** Under a fifth of the compile server does not justify a layout change in every part of the
runtime. Layout work inside the current ABI has as much to win there: headers and storage of 1.6 million arrays take 361 MiB,
and bytes 289 MiB.

**If it is reconsidered**, for instance because programs with many small linked objects come to matter more:

1. **Reserve the range, change no layout.** Behind a build flag, take all pages, module constants and static closures from one
   32 GiB reservation. Check every reference the marker finds against it. This settles whether the range holds the compile
   server on Materia, what fragmentation costs, and whether anything else points outside, and it can be thrown away.
2. **One layout change** for ids and references together, x86-64 first, behind the same flag and a new native ABI version.
3. **Keep it only if** the compile server's resident set falls by at least 12% and neither the self-compile nor the tree
   benchmarks take over 2% more CPU time.

Stop after step 1 if the Materia build does not fit.
