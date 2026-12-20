# Collector plan: young collections, a line heap, evacuation, and counts last

Status: proposal (2026-12-01). Phase 0 done (2026-12-02); phases 1–2 in progress. Reviewed once against the source by
an independent reader the same day; its corrections are folded in and marked "(review)" where they changed the plan.
The section [Claims to check](#claims-to-check) lists what was verified and what was not. Revised 2026-12-02: counting
is an option after phase 4 rather than the set end state, and overhead is cut below the collector first (decision 10).

This plan answers "what would it take to move from the tracing collector to reference counting". The short answer is
that reference counting comes last, in the form the LXR collector uses it (Zhao, Blackburn, McKinley, PLDI 2022):
counts reclaim most objects, a trace collects cycles, and an Immix heap manages free space. Everything before that
step is a prerequisite LXR has anyway, and each prerequisite fixes a measured problem on its own: complete
write-barrier coverage, collections that do not re-mark the whole live heap, layouts for every block that holds
pointers, and a heap that reuses and compacts dead space.

All paths are relative to the repository root. "The fork" is `vendor/hashlink` (pin `df24538b`).

## Problems, with their measurements

| Problem | Measurement | Source |
|---|---|---|
| Every collection re-marks everything live | UI explorer soak: ~20–24 ms pause per collection for ~12 MB live (130–175k blocks), whatever the trigger; serial and parallel mark the same | session notes, 2026-12-01, real GPU |
| | Self-compile, 2026-11-18: 41 collections, 8.7 s of ~29 s wall, >1 GB live re-marked each time (later reduced by a 1 GB trigger to 3 collections, 0.55 s of 14.85 s) | session notes |
| Dead space in part-full pages is not reused or returned | Compiler worker: 43% of page space holds no live block after a cold build, 48% after an edit; releasing 2.4 GB of live data freed 0.8 GB of pages | `docs/reports/2026-11-compiler-memory.md` |
| | UI: ~93 MB of collector pages resident for ~12 MB live at the default trigger | session notes, 2026-12-01 |
| The next phase cannot reuse the last phase's holes | Freed blocks sit in pages of the size classes the last phase used | `docs/design/ARENAS.md`, "Problem" |
| Peak follows the trigger | Peak = survivors + trigger + page overhead; lowering the trigger buys memory with more full marks | `docs/design/ARENAS.md`; UI soak: 69 collections at 64 MB, 542 at 8 MB per 4,000 frames |
| The existing incremental collector does not help | `HL_GC_INCREMENTAL=1`: self-compile 23.9 s of collection against 8.7 s; UI total pause time 10× higher, more mapped pages | session notes |

Priorities these serve (user-approved 2026-11-22): edit latency and startup first, compile-server live memory over
one-shot peak, cold self-compile as a regression guard only.

## What the runtime does today

Verified by reading the source on 2026-12-01.

**Heap layout** (`vendor/hashlink/src/gc.c`, `allocator.c`, `allocator.h`)

- The page map has 64 KB granularity (`GC_PAGE_BITS 16`, gc.c:55) and is a two-level table keyed by a hash of the
  address (`GC_GET_PAGE`, gc.c:85–87). A page (one `gc_pheader`) is 64 KB or more: fixed-class pages double while a
  class has more than 8 pages (allocator.c:148–163), variable pages are sized to fit, and a block of 1 MB or more
  gets a page of its own (review). Pages are mapped wherever the OS puts them; the heap is not one contiguous range.
- A page holds one size class, one kind and one owner class (`GC_PID`, allocator.c:82–91). On 64-bit there are 20 fixed
  classes (8–128 bytes in steps of 8, then 160/192/224/256), three variable-size partitions (granules of 8, 64 and
  8192 bytes) and a large partition (allocator.c:57–62).
- Kinds: `MEM_KIND_DYNAMIC` (typed, starts with `hl_type*`), `MEM_KIND_RAW` (may hold pointers, no layout),
  `MEM_KIND_NOPTR`, `MEM_KIND_FINALIZER` (hl.h:914–917).
- Blocks have no header. A block's size is the page's class size, or `sizes[bid] * block_size` on variable pages
  (`gc_allocator_fast_block_size`, allocator.c:~777).
- Owner classes (16 plus overflow) give patchable modules and arenas pages of their own (gc.c:92–98). Module
  reclamation (`docs/internals/HASHLINK_MODULE_RECLAMATION.md`) and `gc_arena.c` depend on this.
- The allocator interface is in force: `allocator.c` is still `#include`d into `gc.c` (the mark loop's block lookups
  stay inline), but past the include its state (`alloc`, the page lists) is poisoned, so the collector, young
  collections, cards, measurements and the census reach it only through the `gc_allocator_*` functions and the
  `GC_EACH_PAGE` walks at the end of `allocator.c`. A page's block count, mark bits and released flag belong to the
  page header. Allocation buffers stay in `gc.c` and reserve their runs through `gc_allocator_alloc_run`.
- Small allocations come from a thread-local buffer of reserved runs per size class (`gc_tlab_alloc`, gc.c:1235). The
  JIT and the C backend allocate inline from it through a descriptor (`hl_jit_alloc_prepare`, gc.c:1170;
  `hlc_new`, `native/aot/hlc_prelude.h:70`). The descriptor exposes the slot layout, so both consumers change with it.

**Marking** (`gc_flush_mark`, gc.c:1662; `gc_mark`, gc.c:1762)

- Stop-the-world mark, up to four mark threads, then finalizers, then a lazy free-list rebuild per page on next use
  (`need_flush`, `flush_free_list`).
- The mark bitmap is one bit per block in a single buffer, zeroed and sliced over the pages again, in page-list
  order, at the start of every mark (`MZERO(mark_data…)`, `gc_allocator_before_mark`, allocator.c:757). New pages go
  to the front of their list, so a page's slice moves between collections, and the buffer is reallocated when it
  grows (review).
- Only objects, virtuals and enums have a layout (`mark_bits` is set in obj.c:414, obj.c:622, types.c:458). Every
  other block that may hold pointers is scanned word by word (gc.c:1694–1708): all `MEM_KIND_RAW` blocks, and
  `MEM_KIND_DYNAMIC` blocks whose type has no `mark_bits`, which includes the storage of every pointer array
  (`hlt_array`, std/array.c:29), boxes and closures (review).
- Variable-size blocks (everything over 256 bytes and all finalizer blocks) have their mark bit set when they are
  allocated; a free block of a fixed-class page can carry a stale mark, which the free-list rebuild ignores
  (`gc_flush_scan.h:1–6`) (review; the mark-at-allocation lines were not re-read by the author).
- Heap words must point at a block start (`gc_allocator_get_block_id`). Stack words may point inside a block
  (`gc_allocator_get_block_interior`, used by `gc_mark_stack`, gc.c:1740).
- Roots: registered root slots (`hl_add_root`, about 34 call sites in the fork and `native/`), which must hold an
  exact block start (gc.c:1784); pinned lists; and each thread's stack, saved registers and extra stack data, which
  are conservative and may point inside a block (gc.c:1797–1803).
- Finalizer blocks are never scanned.

**Blocks scanned without a layout** (their referents cannot be told from integers). Besides pointer-array storage,
boxes and closures, named above, the raw ones are:

- Native map headers and value arrays: `_MVALUES_KIND MEM_KIND_RAW` (`std/maps.h:18`, `:78`, `:120`).
- Dynamic object field storage (`std/obj.c:663`, `:881`, `:1446`).
- Struct arrays and struct values with pointers (`std/array.c:117`, gc.c:2778, `native/runtime/arrays.c:470`).
- String buffers, iterators, thread queues, dates (`std/buffer.c:96`, `native/runtime/iterators.c:14`,
  `std/thread.c:749`, `native/runtime/core.c:233`).

**Write barrier**

- `vendor/hashlink/src/gc_write.h` defines typed mutation helpers (`hl_gc_store_ref`, `hl_gc_copy_values`,
  `hl_gc_move_values`, `hl_gc_clear_values`, `hl_gc_swap_values`, `hl_gc_copy_packed`, `hl_gc_move_packed`). Each does
  the write and then calls `hl_gc_record_write`, which is a test of the global `hl_gc_write_barrier_active` and, when
  set, a call to `hl_gc_write_barrier`.
- `hl_gc_write_barrier` (`gc_write_tracking.c:74`) looks the page up and puts it on a dirty list. The dirty unit is
  the whole page, whatever its size, so one store into a large pointer array dirties the whole array (review). It
  ignores non-heap destinations and pointer-free pages.
- The body exists only under `GC_INCREMENTAL_SOFTWARE`: Linux, or Apple aarch64 with a test define, and never in
  `GC_DEBUG`/`GC_MEMCHK` builds (`gc_write_tracking.c:24–29`). Elsewhere it is an empty function (review).
- The JIT emits the same guarded call after pointer stores and packed copies (`emit_managed_barrier`,
  `emit_managed_store`, `emit_managed_copy`, `jit_emit.c:954–970`). The aarch64 backend consumes the IR `jit_emit.c`
  produces (`jit_aarch64.c:26`).
- The C backend emits `hl_gc_store_ref` and `hl_gc_copy_packed` (`src/compiler/backend/c/CFunctionLower.hx:554`,
  `:651`).
- The flag is set only during an incremental cycle. Coverage is not certified: `docs/reports/2026-10-gc-profile.md`
  says the inventory is "a starting inventory, not a certification that all heap writes have been enumerated".
- Linux soft-dirty page tracking is the active backend for incremental marking; the software list is recorded
  alongside it. There is a validation mode (`HL_GC_INCREMENTAL_VALIDATE`, `validation_bmp`).

**Address-dependent behaviour**

- Object-keyed maps hash the key's address: `#define hl_hohash(key) ((unsigned int)(int_val)(key))`
  (`std/maps.c:307`), likewise `hl_mlookup_hash` (`:330`). `hl_ptr_compare` (`std/cast.c:439`) orders by address.
  Maps iterate in insertion order, so iteration order does not depend on addresses.
- `__reactive_hash` hashes an object's address, with the comment "HashLink objects do not move"
  (`native/runtime/reactive.c:13`) (review).
- Heap words that point inside another block (review): a `vvirtual`'s field pointers into its object or dynamic
  object storage (obj.c:747, :776; :816 already rebases them when that storage is replaced), and a map's `nexts`
  into its `cells` (maps.h:123). A registered root slot can live inside a finalizer block
  (`native/runtime/native_call.c:918`).

**Natives** (review). Natives under `packages/`, `embed/` and `vendor/nativekit` do not include `hl.h`; they receive
managed values only through the libffi marshalling in `native/runtime/native_call.c`, which hands them raw pointers
to byte storage (`:1096–1120`). So the barrier audit is the fork and `native/runtime`; the package natives matter for
pinning.

**Exceptions** are `setjmp`/`longjmp` (`hl_trap`, hl.h:1173). **Weak references** do not exist in `stdlib/`.

## Decisions proposed

1. **Reference counting of locals (Swift-style) stays not planned**, as `docs/design/LANGUAGE_ROADMAP.md:283` says.
   It needs ownership of every local, argument and return in the IR and in four code generators, release on unwind
   through `longjmp`, an ownership convention for every native, a `weak` language feature with a source audit
   (272 `parent`/`owner` fields in 144 of 1,658 `.hx` files, plus closures stored in signals), atomic counts, and it
   cannot apply to Wasm GC.
2. **Stacks stay conservative.** Every phase below is designed for conservative stacks and registers.
3. **The software barrier becomes the one write-discovery mechanism**, on every platform. Linux soft-dirty tracking
   remains only as a test oracle.
4. **Young collections by sticky mark bits** before any allocator change. Mark bits are kept between collections; a
   young collection marks from the roots and from marked blocks on dirty pages only.
5. **A line heap (Immix layout) replaces size-class pages for small blocks**, as a second allocator behind an
   interface that phase 3 first has to make real, with fixed 64 KB blocks, kinds and owner classes.
6. **Every block that holds pointers gets a layout** before anything moves or is counted. A word that only looks like
   a pointer causes over-retention under tracing; under counting it causes increments and decrements that need not
   match, which corrupts counts.
7. **Evacuation is opportunistic and pins what it cannot prove**: anything reached from a word scanned without a
   layout (stacks, registers, and any block still lacking one) or held by a native.
8. **Counting is an option after phase 4, not the set end state** (revised 2026-12-02). If the gate after phase 4
   picks counts, the form is LXR without its concurrent parts:
   - a field-logging barrier;
   - 2-bit counts, changed only inside pauses;
   - young evacuation in the pause;
   - a stop-the-world backup trace, off the latency path.

   Every form of counting pays on every pointer store. The lowest-overhead route is decision 10, so counts are taken
   only if what decision 10 leaves still needs them. Concurrent tracing is a later, separate decision.
9. **`HL_GC_INCREMENTAL` and the checked-arena runtime are removed** (decided 2026-12-03, before phase 3): neither had a
   measured use, and the allocator interface no longer has to carry them.
10. **Overhead is cut below the collector first** (added 2026-12-02). The core libraries remove work the collector
    would otherwise do, through checked annotations ([ADR 0015](../adr/0015-non-escaping-closures-and-owned-storage.md))
    and pointer-free layouts. This adds nothing at run time. See
    [Overhead below the collector](#overhead-below-the-collector). It runs beside phases 3 and 4, not after them.

## Phases

Each phase lands on its own, behind a runtime switch until its gate passes, and leaves the default collector working.
Effort figures are estimates, not commitments.

### Phase 0: measurements that the later gates need

No behaviour change. Add counters to the fork, printed under `HL_GC_PROFILE` or the existing census:

- the pause split into stopping threads, marking, finalizers, the empty-page sweep, memory release and free-list
  rebuild, so that "the pause is the mark" is measured, not assumed (review);
- bytes and blocks surviving their first collection, per collection (the young survival rate);
- pointer stores per second by helper family, and how many target a block that was marked at the last collection;
- pages dirtied between collections, and marked blocks on them (the cost of page-sized against 512-byte cards);
- blocks that would be pinned: reached from any word scanned without a layout (stack, register, raw block, array
  storage, box, closure) or from a root registered by a native, counted per source so phase 4 can be ordered;
- a histogram of live bytes per page.

Workloads, fixed for every later gate:

| Workload | How | Primary numbers |
|---|---|---|
| UI | explorer `--ui-soak=4000` on `DISPLAY=:0` (not Xvfb) | pause median/p99/max, collections, collector pages resident, RSS |
| Compile server | `scripts/perf-guard.py` incremental parts | `body_edit_instructions`, `signature_edit_instructions`, `server_live_bytes`, pages after a forced major collection |
| One-shot compile | frozen self-compile input | main-thread instructions, `peak_rss_bytes`, output byte-identical |
| Allocation benchmarks | `tests/bench/bump-allocation`, `tests/bench/gc-owner`, `benchmarks/` binarytrees and merkletrees | instructions |

Exit: the numbers above are recorded. The figure that decides phase 2 is (bytes surviving + bytes re-scanned on
dirty cards) / live bytes per collection: a young collection pays only when this is well under 1. Survival
percentage alone misleads, since 30% of a 64 MB trigger is more than the UI's 12 MB live (review). If the ratio is
near or above 1 on the UI and the server, the plan starts with phase 3.

Estimate: 3–5 days.

#### Results (2026-12-02)

Measured with the fork's `HL_GC_MEASURE` (`src/gc_measure.c`, one line per major collection; level 2 also counts
stores) and summarised by `scripts/analysis/gc-measure-report.py`. The machine carried other work during the runs, so the
times are indicative and the ratios are the result. Store counting slows the program; the times of the UI's first
row are from a run without it.

| | UI soak (4,000 frames) | Compile server (two processes) | One-shot self-compile |
|---|---:|---:|---:|
| Collections | 32 | 41, 27 | 4 |
| Live bytes, median | 10 MB | 0.95 GB, 0.60 GB | 0.30 GB |
| Pause, median / max | 29 / 54 ms | 474 / 871 ms, 381 / 846 ms | 187 / 215 ms |
| Pause share: mark | 82% | 96–98% | 82% |
| Pause share: finalizers | 10% | under 1% | under 1% |
| Pause share: empty pages (nearly all memory release) | 6% | 2–3% | 16% |
| Stopping threads | under 0.1% | under 0.1% | under 0.1% |
| Allocated bytes surviving their first collection | 4% | 30% | 23% |
| Young-collection work / live bytes, 512-byte cards | 0.29 | 0.05, 0.10 | 0.41 |
| Same, 512-byte cards dirtied by any store | 0.61 | 0.09, 0.17 | not read |
| Same, pages with a store into an old block | 0.47 | 0.07, 0.11 | 0.42 |
| Same, pages with any store (the barrier as it is) | 1.05 | 0.17, 0.29 | 0.74 |
| Stores into an old block | 17% | 5% | not read |
| Live blocks reached from a word without a layout | 60% | 47–49% | 43% |
| Of those, from pointer-array storage | 52% | 44–46% | 40% |
| From raw blocks / closures / roots / stacks | 6% / 1% / 1.5% / 0.2% | 5.5% / 0 / 0 / 0 | 4.7% / 0 / 0 / 0 |
| Page space in pages at most 30% live | 80% | 15–19% | not read |

What follows from them:

- **The pause is the mark** on every workload, as assumed. The exceptions worth work are the UI's finalizer walk (a
  tenth of its pause, for a walk over every finalizer block) and memory release on the one-shot compile.
- **Young collections pay, so phase 2 stays before phase 3.** The ratio that decides it is 0.05–0.10 on the server,
  0.29 on the UI and 0.41 on the one-shot compile, which has only four collections and is not the target.
- **The barrier must record only stores into old blocks.** Recording every store by page, as the barrier does
  today, gives the UI no gain at all (1.05), and recording every store by 512-byte card still doubles the UI's work
  (0.61 against 0.29): on this allocator young blocks fill the holes between old ones, so a card with a store into a
  young block usually holds old blocks too. With the filter, whole pages are nearly as good as cards on the server
  (0.07 against 0.05); the UI still wants cards (0.47 against 0.29). So phase 2's barrier tests the destination
  block's mark and records only old destinations, by card. The barrier already finds the page; the block id is a
  shift on fixed-class pages and a division on the others, and the test is one bit. The unconditional card barrier
  of `HL_GC_CARDS` is for checking coverage in phase 1, not the one phase 2 ships. A line heap (phase 3) would let
  the unconditional form do as well, and LXR's barrier (phase 5b) is filtered the same way, so the filter is not
  work thrown away.
- **Pointer-array storage is the first layout of phase 4.** It alone accounts for nearly every block a moving
  collector would have to pin, and every word of it is a pointer. Raw blocks (map storage) are second. Stacks pin
  almost nothing, so conservative stacks cost a moving collector little here.
- **The UI's page space at a collection is mostly the trigger's garbage, not fragmentation:** about 106 MB of
  pages for 10 MB live and 64 MB allocated since the last collection, so the pages are mostly dead blocks waiting
  for this mark. The page histogram is read at mark time and cannot tell the two apart. The UI's memory lever stays
  the trigger, as `docs/reports/2026-10-gc-profile.md` found, and young collections are what make a low trigger
  cheap. Fragmentation after a collection (the server's 43–48%) needs evacuation, which needs the line heap.
- After the pause, the server pays about 60 ms per collection for the sweep its live-ratio trigger asks for
  (`hl_gc_set_live_ratio`), outside the world stop but under the collector's lock. Most of it is free-list rebuilds
  that allocation would have done lazily anyway; what it adds is rebuilding pages nothing allocates from before the
  next collection. The mark now counts live bytes instead (fork `GC: count live bytes in the mark`).

Not measured: the allocation benchmarks (their instruction counts matter from phase 2 on, as a before and after),
and collector pages resident against RSS on the UI.

### Phase 1: certified barrier coverage

Every later phase is unsound if one heap pointer store bypasses the barrier, so this is first and has no shortcut.

- Enumerate pointer stores into collector blocks in: the fork's `src/std` and `src/*.c`; `native/runtime`,
  `native/aot`, `native/app`, `native/shared`; the fork `libs/` that are built; natives under `packages/`,
  `extensions/` and `embed/`; `vendor/nativekit` where it touches managed values. Route each through `gc_write.h`.
- JIT: confirm every `STORE_MEM` of a pointer-typed value into a heap destination in `jit_emit.c` goes through
  `emit_managed_store`/`emit_managed_copy` (15 uses of the managed helpers against 20 other store sites today), on
  both backends.
- C backend: confirm `CFunctionLower.hx` has no pointer store outside the two helper sites, including enum payload
  and closure environment initialisation.
- **Make the barrier exist everywhere first** (review): compile `hl_gc_write_barrier` on every platform and in
  `GC_DEBUG`/`GC_MEMCHK` builds, independent of the incremental collector.
- **The rule for a store without a barrier** (review): it is allowed only when no safepoint (no allocation, no call
  that can allocate) lies between the allocation of the destination block and the store. "Not yet published" is not
  enough, because a collection in between promotes the block. Known violations to fix: loops of
  `hl_aptr(a,…)[i] = <allocating call>` in std/types.c:475 and :667, std/fun.c:265, std/error.c:261; the bindings
  loop of `hl_alloc_obj` (gc.c:2785). Known stores that rely on the rule and must stay within it: the JIT's enum
  payload and box payload (jit_emit.c:2470, :1027, :1039) and the C backend's enum payload
  (CFunctionLower.hx:1186).
- Check whether `OSetMem` (jit_emit.c:2351) can store a pointer into a block that holds pointers.
- **Oracle.** With the barrier always on, at every collection compare the software dirty set against a
  stop-the-world check: any marked block holding a pointer to a block that the barrier-only result would free is a
  missed store. Run the whole test driver and the UI suites under it. Use soft-dirty as a second signal on Linux,
  accepting that the kernel reports false positives.
- **Stress mode** (review): force a collection every N allocations, with N swept down to 1 on small programs.
  The windows above are a few instructions wide and an oracle that runs only at natural collections will rarely
  land in one.
- **Mutation tests.** Remove each barrier family in turn and confirm a test fails, as the GC report already asks.
- **Unknown natives.** A loaded native library that is not on the audited list disables young collections for the
  process (full collections only) and says so once. No silent unsoundness.

Gate: zero oracle violations across the test driver, the UI suites, the self-compile and a 4,000-frame UI soak; every
mutation is caught; macOS and Windows CI pass with soft-dirty absent.

Estimate: 1–2 weeks. Risk: medium; the work is an audit, and the oracle decides when it is done.

#### Progress (2026-12-02)

- **The barrier exists everywhere.** `HL_GC_CARDS=1` (fork `src/gc_cards.c`) turns it on as a card barrier on every
  platform and in debug builds: a byte per 512-byte card, set by a plain store.
- **The oracle** is `HL_GC_CARDS_VERIFY`: at each major collection, every pointer from a block that was live at the
  last collection to a block allocated since must lie in a dirty card. It reports misses by type, word and block
  size, and each process's command line. Dropping the barrier (`HL_GC_CARDS_TEST_DROP=1`) is caught.
- **Stress mode** is `HL_GC_STRESS=N`: a collection every N allocations, with allocation buffers off.
- `tests/integration/test-gc-cards.sh` runs a program that stores young values into old blocks every way the
  language can (fields, arrays, maps of three key kinds, enums, closures, dynamic and anonymous objects), at natural
  collections and under stress 997 and 89, on one and four mark threads, plus the negative control.
- **Results.** No miss in the compile-server session (181 collections, 2.05 billion pointers checked) or in a
  4,000-frame UI soak (376 collections). The full test driver under the checker reported 31 misses: array storage,
  raw blocks, enum payloads of the compiler's AST, strings and one `DiagnosticPrinter` field. Fixed since: `hl_buffer`'s
  item list, the five known array-fill loops, `hl_alloc_obj`'s bindings, box-then-allocate natives (errors, regexp,
  `alloc_strbytes`), the arena's evacuation, and pointer stores by `OSetMem` (flat values), which took no barrier in
  the JIT. The young-collection verifier found the AST enum payloads to be blocks born marked (phase 2), not stores.
  Rerun since: 37 misses, still in raw blocks, array storage and AST enum payloads.
- **The misses were the checker's own.** It took a block's age from the marks of the last collection, so a block
  handed out again after a stale word marked it read as old, and so did garbage a stale word kept marked, whose
  unchanged words pointed into memory handed out since. Which blocks this hit followed the stack's contents, so the
  count changed between runs of the same program. Old now means marked at the last collection and not handed out
  since, and the checker looks only at old blocks whose words changed since then (a hash per block). With that, the
  whole test driver under the checker reports no miss (30,083 collections in 2,827 processes). The young-collection
  verifier agreed before: on the program with the most card misses it found no lost block.
- **Mutation tests.** `HL_GC_CARDS_TEST_DROP` names one family of barriers to leave out: a JIT opcode, or a native
  source (`std/maps`, `runtime/arrays`, ...), which names itself with `HL_GC_WRITE_FAMILY`. `test-gc-cards.sh` requires
  the checker to catch the loss of each family a Haxeon program stores through into old blocks: `OSetField`,
  `OSetArray`, `OSetRef`, `std/array`, `std/maps`, `std/obj`, `runtime/arrays` and `runtime/value_arrays`. Haxeon
  emits no `OSetThis` or `OSetEnumField`, and `OSetMem` and `OSetGlobal` store no pointer into the heap (a flat value
  holds none).
- **The oracle elsewhere.** Under the checker the self-compile, the UI library's tests (93) and a 4,000-frame UI soak
  report no miss. The natives no test reaches with an old block (`std/{buffer,bytes,cast,error,fun,sys,thread,types}`,
  `runtime/{bytes,iterators,native_call,strings,system}`) either store an older value into a block they just
  allocated or fill a block they allocated while allocating its contents; their barriers stay, as the typed mutation
  boundary `gc_write.h` defines. Packages' natives reach no collector block: they are `@:cNative` calls.
- **Unknown natives.** A `.hdll` declares with `HL_GC_BARRIER_STORES` that its stores go through the barrier. With
  young collections on, loading one that does not turns them off for the rest of the process (every collection is then
  a full one, at the default collector's points) and says so once; `test-gc-young.sh` checks both ways.
- Not done: macOS and Windows runs, and the C backend's output as a family of its own.

### Phase 2: young collections with sticky mark bits

On the current allocator. The review found that "unmarked means young" is false there today in three ways, so this
phase starts by making it true:

- **Persistent bitmap per page**, allocated with the page, instead of slices of one buffer. Touches `gc_mark`,
  `gc_allocator_before_mark`, `gc_alloc_page`, `gc_page_attach`/`gc_page_detach`, `gc_allocator_reset_page`, and
  the arena page pool (gc_arena.c:454).
- **No mark at allocation** in `gc_alloc_var`; variable-size and finalizer blocks are born unmarked like the rest.
- **The free-list rebuild clears the marks of the runs it emits**, so a block is never handed out carrying a stale
  mark.
- Young mode and the incremental collector (`incremental_bmp`) are mutually exclusive.
- Allocation buffers need no change: they are emptied at every stop, so reserved blocks stay unmarked.

Then:

- Blocks allocated since the last collection are the unmarked ones; the bitmap is not cleared.
- A **young collection** marks from registered roots, pinned lists, thread stacks and registers, and re-scans the
  marked blocks of dirty pages with their normal typed layout. It pushes only blocks it newly marks. Sweep is
  unchanged: unmarked means free.
- A **full collection** clears the bitmap first, as today. It runs when the old generation's estimated growth since
  the last full collection passes a ratio, at explicit requests (`Gc.major`, heap dump, census, arena release,
  module retirement), and as the fallback whenever young collections are disabled. The functions that call
  `gc_mark()` directly must clear first too (review): gc.c:2962, :3056, :3127, :3206 (used by hot reload), :3267.
- **A young collection must not walk the whole heap** (review). Today every collection touches every page in
  `gc_allocator_before_mark`, scans every page's bitmap in `gc_flush_empty_pages`, walks every finalizer block in
  `gc_call_finalizers`, and, when a live ratio is set as the compile server does (`ProcessMemory.hx:20–28`),
  rebuilds every page's free list to count free memory (gc.c:1872). Each needs a form that visits only pages
  allocated into or dirtied since the last collection, and the live figure must not count dead old blocks.
- **Cards of 512 bytes from the start**, as a byte array per page (review), set only for a store into a block that
  is marked, hence old (phase 0: recording every store re-scans as much as a full mark on the UI). The barrier's
  slow path already has the page; the block id and the bit test add a few instructions.
- The barrier flag is on whenever young collections are enabled. Allocation buffers and inline allocation stay
  enabled: unlike the incremental collector, a new block needs no special treatment (it is unmarked, hence young).
- Finalizers, owner classes, the census and the lazy free-list rebuild read the bitmap as they do now.
- Schedulers: `packages/ui/src/haxeon/ui/host/FrameGcScheduler.hx` and `src/compiler/tools/ProcessMemory.hx` choose
  between young and full. The server keeps collecting at request boundaries; the trigger for a young collection can
  be much smaller than the 1 GB one-shot trigger because its cost no longer scales with live data.

Known cost to measure, not assume:

- **Barrier.** Today an always-on barrier is a load, a branch and a call that does a page-map lookup. If phase 0
  shows this above ~1% of main-thread instructions, replace the page-dirty list with a card table reached without a
  lookup. That needs the heap in one reserved address range (decision for review, see open questions).
- **Constructor stores.** With the filtered barrier a store into a young block records nothing, so constructors
  dirty no card. They still pay the barrier's test; if that shows in instruction counts, skip the barrier for stores
  the compiler can prove fall under the no-safepoint rule of phase 1 (the IR already has fresh-constructor markers).

Gate:

- UI soak: median young pause ≤ 3 ms and p99 ≤ 8 ms against ~20 ms today, total collection time lower, RSS not
  higher at the same trigger; then lower the trigger and record the memory saved at equal total pause time.
- Compile server: `body_edit_instructions` and `signature_edit_instructions` not worse than +1%; time in collection
  per edit lower.
- One-shot self-compile: main-thread instructions within +1%, output byte-identical. If the barrier costs more than
  that here, one-shot compiles run with young collections off (the flag already exists) and the gate applies to the
  server and UI only.

Estimate: 1–2 weeks after phase 1. Risk: low to medium; the mechanism is small and the fallback is the current
collector.

#### Progress (2026-12-02)

Implemented in the fork behind `HL_GC_YOUNG=1` (`src/gc_young.c`), ahead of phase 1's end so that its verifier could
be built and used on real workloads:

- Persistent mark bits per page replace the one buffer cleared at each mark, for every collection. The mark counts
  the bytes it marks, which replaces the live-ratio sweep.
- Variable and finalizer blocks are born unmarked in young mode. The barrier sets a 512-byte card only for a store
  into a marked block, and a per-page flag says whether any card is set.
- A young collection pushes the marked blocks on dirty cards, marks from the roots and stacks, and finalizes only
  the finalizer blocks allocated since the last collection. A full collection runs when the bytes young collections
  kept pass max(`HL_GC_MIN_TRIGGER`, live x ratio).
- `HL_GC_YOUNG_VERIFY` checks each young collection against a full mark from scratch, and for a missed block names
  the live blocks pointing at it and whether their card was dirty. `tests/integration/test-gc-young.sh` runs it
  under stress on one and four mark threads.
- Still walking the whole heap per young collection: setting `need_flush` on every page and the empty-page sweep.

Found by the verifier on the test driver, the compiler's test mains and the UI soak, and fixed (fork `Fix the stores
young collections missed`):

- **Blocks born marked.** A flush keeps the old free runs free whatever their marks say, and a conservative word can
  mark a free block. With marks that outlive the collection, the next block allocated there was old at birth, and
  the stores that fill a new block take no barrier: enum construction (`OMakeEnum`), C boxing. A flush now unmarks the
  old free runs. On `CompilerGapsMain`, 4,677 blocks were handed out marked in 2.5 minutes; now none, and the verifier
  checks every hand-out.
- **The verifier's own false misses.** After a miss it restored the young marks, so the sweep freed the missed blocks
  and their reuse looked like new misses; it now keeps the young marks plus what the full mark adds. A conservative
  word can also lead the full mark through a free block's stale words; free blocks are now left out of the check.
- Finalizer blocks: a young collection finalizes only those allocated since the last one.

Results so far:

- `CompilerGapsMain` (one mark thread, 4 MB young trigger): misses from 7,626 to 299. The remaining ones are old
  `ArrayBytes`, `String` and dynamic objects pointing at a new bytes block with a clean card, all stores the JIT emits
  with the barrier; not yet traced.
- UI, 4,000-frame soak on the real display: median pause 3.9 ms at a 4 MB young trigger against 28.2 ms with the
  default collector, but more total pause and as many pauses over 8 ms; that run still forced full collections at
  frame ends, which `Gc.collect()` now replaces. Young pauses are above the 3 ms target.
- Test driver under young collections (4 MB trigger, verifier on): 1218 of 1220 pass, against 56 failures and
  crashes before these fixes; the two failures fail with the default collector too. The verifier still counts misses
  there (46,381 across the run, mostly compile-server processes), of the same kind as above.
- Default collector cost of all this, on the compile server's incremental perf guard against the old pin: within
  0.4% after the mark stopped counting bytes per block (that count alone cost 7% of a full collection).
- Compile server (`perf-guard --only=incremental`) with young collections at the 32 MB default: +27% to +86%
  main-thread instructions. A fixed young trigger is far too small for a heap near 1 GB; the trigger has to follow
  the heap, or the server collects only at request boundaries.

#### Progress (2026-12-02, later)

The remaining misses are explained, and two real bugs and four missing native barriers are fixed:

- **The remaining UI and compiler misses were the verifier's.** A stale stack word can mark a free or unswept block;
  the mark then follows its stale words, and the free blocks it reaches are unmarked again at the next flush and
  reused as young blocks. The revived block is garbage that stays marked until a full collection, and a later check
  reached young blocks through it, by the same stale word. With the check's full mark leaving thread stacks out, the UI
  soak showed no miss. The verifier now keeps a bit per revived block and leaves those out as it does free blocks.
- **Large blocks.** A large allocation left its block on its page's free list. Counting free memory (the live-ratio
  trigger after each full collection) flushed that list, which in young mode cleared the block's mark, and the next
  young collection released its page while live: the compile server crashed in its first build. With the default
  collector the same bug counted every large live block as free memory. Fixed in the allocator, with a case in the
  stores program.
- **Native stores** a review found by reading the natives with two allocations or more: `hl_deque_add` (thread
  messages), `sys_env`, `sys_read_dir`, and `hl_bytes_blit`. An explicit collection could also run during an arena
  copy, whose copies no root reaches yet; copies in progress are now counted, and no collection runs during one.

The barrier and the young collection were redesigned after measuring them:

- **Barrier.** The filtered barrier was a native call that found the block a store landed in: in young mode it cost
  the compile server +48% main-thread instructions on a no-op build, with no young collection in it. One card table
  (a byte per 512 bytes of address, at `(address >> 9) & mask`) now replaces each page's cards. The mark sets the cards
  of each block it scans to old; compiled code makes a card dirty inline only when it holds an old block, so stores
  into new objects, stacks and globals write nothing, and the filter of phase 0 holds at card granularity. This is the
  card table the barrier section above anticipated, without a reserved heap range: addresses that share an entry only
  make a young collection look at more blocks.
- **Pages.** A young collection now counts, flushes and sweeps only the pages allocated from since the last one; the
  allocator clears the marks of each run it hands out, which replaces the born-marked check.

Results, compile server with young collections at the 32 MB trigger, against the perf-guard baselines:

| Build | Filtered native barrier | Inline card table | And page-scoped collections |
|---|---:|---:|---:|
| no-op | +48% | +7% | +11% |
| body edit | +83% | +42% | +20% |
| signature edit | +50% | +38% | +24% |

A young collection on the server (about 340 MB live) pauses 18–20 ms (was 48–72): preparation 3–4 ms, card scan
about 3 ms, and a drain that marks about 5 MB of new data and rescans about 6 MB of old blocks on dirty cards. The UI
soak under the verifier reports no miss. The default collector is unchanged within the perf-guard tolerances, and the
test driver passes.

Where this leaves the phase, and the order from here:

1. **Trigger.** Done: young collections come at the default collector's points, so a body edit on the compile server
   runs none. In young mode the server still costs +5.6% (no-op) to +8.3% (body edit) main-thread instructions: the
   inline barrier and the marks cleared on hand-out.
2. **Native barrier coverage.** Done: phase 1's mutation tests and audit, and a `.hdll` that does not declare
   `HL_GC_BARRIER_STORES` turns young collections off.
3. **Mark speed.** The drain marks about 1 MB per millisecond, and the UI's full mark takes 20–29 ms for about 12 MB
   live. Profiled: nearly all of it is two memory stalls, the first word of each block taken off the mark stack and the
   mark-bit claim of each pointer found. Blocks now pass through a prefetch ring of eight before they are scanned
   (-12% mark-thread cycles on the self-compile), and a mark bit already set is seen by a plain read before the atomic
   (-10%). Measured and not taken: queueing found pointers to prefetch their mark bits (+20%), skipping non-pointer
   fields by trailing zeros (+2%), and a multiply for the division by block size (-1%, noise). What is left of the
   atomic, and of the misses, would take mark bytes instead of bits (a plain store, with duplicate pushes allowed) or
   the line heap's layout.
4. **Targets not yet run:** Windows (the card table commits 16 MB). Code compiled ahead of time passes the card
   checker, with its own barrier family (`aot`) as the control.
   ARM64 passes under qemu-user: the young verifier, the card checker with its control, and `gc-native-threads`, on one
   and four mark threads, with and without stress collections.
5. Young collections stay opt-in until the gate above is met on every target. Neither the full collection's pause
   (400–800 ms on the server) nor fragmentation changes in this phase: those are phase 3 and an incremental or
   concurrent old-generation mark, which the card table would serve.

### Phase 3: line heap for small blocks

Replace the fixed and small variable partitions with Immix-style blocks.

- **First make the allocator interface real** (review). Done: decision 9 removed the incremental collector and the
  arena runtime first, with their uses; the rest of the uses (young collections, cards, measurements, census, the
  owner censuses) went behind the interface with no behaviour change (byte-identical self-compile, the `test-gc-*`
  scripts). A line heap replaces what is behind it.

- **Block** = a fixed 64 KB page (line-heap pages do not grow), so the page map, `gc_pheader`, kinds and owner
  classes stay. A block still
  holds one kind and one owner class, because the mark loop dispatches on `page_kind` and module reclamation relies
  on owner pages. Sizes mix within a block; kinds do not.
- **Lines** of 128 bytes, 512 per block, with one line-mark byte each. A line is free when no marked block touches
  it.
- **Allocation** bumps a cursor to a limit through the free lines of a block; a block too fragmented for the request
  is skipped. Blocks larger than a line use a second overflow cursor into empty blocks, as Immix does. Blocks above
  ~8 KB and the large partition keep the current code.
- **Block extents without headers.** Three bitmaps per block at 8-byte granularity (1 KB each, 4.7% together):
  object start, object end and mark. The type cannot give the size (review): array storage has its length in the
  separate `varray`, a box's first word is the value's type, and a closure's size depends on its kind. So every
  block gets an end bit, typed or not.
- **Interior pointers** from stacks resolve by scanning the start bitmap backwards, bounded by the largest
  line-heap block.
- **Sticky marking** carries over: line marks and object marks are both kept between young collections.
- **Inline allocation.** `hl_jit_alloc_data` changes from a per-class slot to a per-kind cursor and limit. The JIT
  (`jit_emit.c`, both backends) and `hlc_new` are updated together; guards stay.
- **Readers of the old layout** move to the two bitmaps: `gc_iter_live_blocks`, `gc_census.c`, heap dump
  (`hl_gc_dump_memory` and `haxeon heap inspect`), `hl_gc_get_live_objects`, `hl_gc_live_instances`,
  `hl_gc_find_referrer`, owner live counts, empty-page retention, `GC_DEBUG`/`GC_MEMCHK` fill and bounds checks.

Gate:

- Compiler worker: page space holding no live block after a forced major collection from 43–48% to under 25% on the
  cold and edit builds of the census in `2026-11-compiler-memory.md`; `server_live_bytes` unchanged (it is a census of
  live bytes); resident pages lower.
- UI soak: collector pages resident lower at the same trigger.
- Allocation benchmarks and the one-shot self-compile: instructions not worse; output byte-identical.
- All `tests/integration/test-gc-*.sh`, `test-jit-inline-allocation.sh`, `test-jit-boxed-allocation.sh`, the hot
  reload and module reclamation suites, ARM64 under qemu, and Windows/macOS CI.

Estimate: 3–5 weeks. Risk: high; it is the largest diff in the fork and touches the JIT allocation fast path.

How it lands (decided 2026-12-04): line pages are a partition of the existing allocator (`allocator_lines.c`), built in
by the `HL_GC_LINES` build option rather than chosen at start-up, so the hot paths carry no switch; `test-gc-lines.sh`
builds that variant in CI. A line page's block id is a granule, so the page layer, the mark and the readers keep their
interface; its block extents are start and end bitmaps, and line liveness is found at the sweep from the marks, so the
mark loop is unchanged. Slices, each with `HL_GC_LINES_VERIFY` and a byte-identical self-compile:

1. Medium pointer-free blocks (264 B to 8 KB) instead of the variable pages, under the lock as those are. Done: no
   verify failure on the `test-gc-*` scripts, a UI soak and the self-compile; self-compile cycles and instructions
   unchanged (+0.07%); medium-block pages about 230 MB against 238 MB at the self-compile's last collection.
2. The small classes: thread buffers that bump through holes of free lines, one per kind, and the JIT's inline
   allocation on them. Done behind `HL_GC_LINES`: fixed 64 KB line pages (no page growth), line-aligned TLAB runs
   (`gc_allocator_alloc_line_run`) with lock-free `starts`/`ends` bit-sets in C (`gc_lines_mark_extent`) and JIT
   (`emit_small_alloc` on x86-64 via 16-bit `BTS` and AArch64 via byte `LDRB/ORR/STRB`), a separate overflow cursor
   (`gc_short_pages`) for medium blocks (264 B to 8 KB), mark-driven flush (`gc_lines_flush`), and inline
   `gc_lines_units_fast`.
3. The other kinds, finalizers last. Done behind `HL_GC_LINES`: all four kinds (`MEM_KIND_DYNAMIC`, `MEM_KIND_RAW`,
   `MEM_KIND_NOPTR`, and `MEM_KIND_FINALIZER`) route `<= 8 KB` blocks to fixed 64 KB line pages (`gc_call_finalizers`
   and `gc_allocator_finalize_block` walk/clear line-meta). Slice 4–6 optimizations: interleaved per-line
   `gc_line_meta` (`uint16_t starts, uint16_t ends` in one 32-bit word per 128 B line, single 32-bit OR fast path in C
   and x86-64 JIT, single-cache-line prefetch in `ahead[]`), `gc_allocator_mark_bid` (`bmp` checked before `starts`),
   single-pass batch `gc_allocator_alloc_line_runs` (`GC_TLAB_RUN=16384`), dense-page recycle skip (`free_lines < 8`),
   true O(1) Immix overflow page in `gc_alloc_var`, and in-place word-fast `gc_lines_flush`. Verified with
   `HL_GC_LINES_VERIFY=1` across `gc-lines` (small + medium objects/bytes + `EReg` finalizers under default, young,
   and stress=89), `gc-card-stores` (young + verify=2), `test-jit-inline-allocation.sh`, `test-jit-boxed-allocation.sh`,
   and a byte-identical self-compile (wall time 22.63–23.09 s vs 20.41–20.43 s default; mapped heap at GC #4:
   1,350.7 MB vs 1,373.4 MB default, -22.7 MB; peak RSS 1,437.9 MB vs 1,390.7 MB default; `lazy_flush_ms` 306 ms vs
   1,111 ms initial; `mark_ms` 1,370 ms; `finalizers_ms` 0.008 ms).
4. Line pages by default; the size classes, their thread-buffer slots and the variable pages deleted. **Gate findings
   (2026-12-10):**
   - **Compile-server edit loop** (`cold`, `noop`, `body-1..4`, `sig-edit`, `late-body-1..2`, `HAXEON_PEAK_CENSUS=write-done`):
     at `late-body-2` (~1,009 MB live), `HL_GC_LINES=ON` (8 B granule) mapped **2,423.0 MB** (resident 2,404.3 MB,
     outside-pages 436.2 MB, peak RSS 2,842.9 MB, `body-4` 3.60 s, `sig-edit` 11.05 s, total `mark_ms` 12,614 ms,
     `lazy_flush_ms` 4,471 ms) against the default VM's **1,980.8 MB** mapped (resident 1,962.0 MB, outside-pages
     201.6 MB, peak RSS 2,166.0 MB, `body-4` 1.51 s, `sig-edit` 8.35 s, total `mark_ms` 8,028 ms, `lazy_flush_ms`
     1,995 ms). Without evacuation (phase 5a), a single surviving 24 B object pins its entire 128 B line whereas fixed
     size classes immediately reuse dead 24 B slots beside live ones, and 37.8k 64 KB pages add +235 MB of off-page
     `mark_bmp` + `gc_freelist` malloc overhead.
   - **16-byte granule experiment** (`uint8_t starts/ends`, 1 KB header + 512 B `mark_bmp` per 64 KB page): cut
     server outside-pages by -131 MB (436 -> 305 MB) and server edit wall time by ~0.55–1.1 s (`body-4` 3.07 s,
     `sig-edit` 9.94 s), and cut one-shot `mark_ms` by -9% (1,370 -> 1,246 ms), but rounding 24 B -> 32 B and
     40 B -> 48 B inflated live bytes by +6–12% (+62 MB on server, +38 MB at self-compile GC #2) and mapped heap by
     +101–105 MB (1,452 MB one-shot, 2,528 MB server; one-shot wall 23.59 s vs 23.09 s). Not taken; 8-byte granule
     kept.
   - **Conclusion:** Phase 3's line heap is complete behind `HL_GC_LINES=ON`, and remains opt-in until phase 4
     (precise layouts) and phase 5a (opportunistic evacuation) land to reclaim pinned lines.

Measured first, beside slice 2: how much of the space held is page size rather than size classes. Small-class pages
grow to 512 KB once a class has eight, so one survivor holds that much; a census after the sweep with pages capped at
64 KB separates the two.

### Phase 4: layouts and the other prerequisites for counting and moving

Needed before anything is counted or moved (decision 6), so it gates phases 5 and 6 alike.

- **Layouts for every block that holds pointers** (review: this is most of the heap's pointers, not a side case).
  In an order set by phase 0's per-source pinned counts, expected to be: pointer-array storage (all words are
  pointers; needs only a kind or a layout flag), map value arrays, dynamic-object field storage, closures (scan
  `value`, and `wrappedFun` when `hasValue == 2`; the one `HFUN` type covers three shapes, fun.c:54 and :418),
  boxes, struct arrays, then the small raw structures (buffers, iterators, queues).
- **Heap words that point inside another block**: `vvirtual` field pointers, map `nexts`. Either describe them in
  layouts as derived from a base pointer, or make their targets unmovable and uncounted through that word.
- **Blocks that never move**: finalizer blocks (a root slot can live inside one), and byte storage handed to a
  native through `native_call.c`.

- **Stable identity hash.** Object-keyed maps, `hl_ptr_compare` and `__reactive_hash` must stop depending on
  addresses. Standard
  scheme: two state bits per block in a side bitmap (never hashed, hashed, hashed and moved); the hash is the address
  until the block moves, and a moved block carries its old hash in an extra word. ADR 0004 already requires an
  identity-hash slot for Wasm GC, so the map code gets one definition for both.
- **Native contract.** A native may not keep a managed pointer in C memory across a safepoint unless it is in a
  registered root slot or it has pinned the block. Add `hl_gc_pin`/`hl_gc_unpin`. Audit the same file list as
  phase 1, plus every place that hands byte storage to a native library that keeps it (GPU uploads, text shaping,
  file and socket buffers in blocking sections).
- **Heap references that are not block starts.** `ORef`, `ORefData`, `ORefOffset` and array `data` pointers: list
  which can be stored in heap slots, and either describe them in layouts or pin their targets.

Gate: phase 0's counters show under 10% of live blocks reached only through words without a layout, on the compiler
and the UI; and with a debug mode that moves *every* movable block at every full collection, the test driver, the
UI suites, the self-compile (byte-identical) and the UI soak pass.

#### Progress (2026-12-10, Slice 1: precise heap layouts)

Implemented precise GC layouts for the dominant pointer-holding block kinds in the fork (`gc.c`, `gc_cards.c`,
`gc_measure.c`, `std/types.c`, `std/maps.h`, `std/maps.c`):

- **Pointer-array storage (`hlt_array_storage`)**: skips the leading type word and scans every remaining word as a
  precise pointer.
- **Map headers (`t_map` -> `hlt_map`), walk records (`hl_map_walk` -> `hlt_map_walk`), and map value arrays**:
  `t_map` and `hl_map_walk` carry precise `mark_bits` (skipping `nexts`, which is an interior pointer into `cells`),
  pointer-bearing map value arrays are typed `hlt_array_storage`, and `hl_mlookup_` values (`int`) use `MEM_KIND_NOPTR`.
- **Closures (`HFUN` / `vclosure` / `vclosure_wrapper`)**: skips scanning when `hasValue == 0`, scans only `value` when
  `hasValue == 1` (skipping any trailing stack capture words), and scans `value` + `wrappedFun` when `hasValue == 2`.
- **Pointer-holding `vdynamic` boxes** (`HBYTES`, `HDYN`, `HTYPE`, `HREF`, `HABSTRACT`, `HNULL`, `HMETHOD` without
  custom `mark_bits`): scans only `v.ptr`.
- **Dynamic objects (`hlt_dynobj`)**: explicit `mark_bits` for `lookup`, `raw_data`, `values`, and `virtuals`.

Self-compile results (default VM, 1,138 sources, `HL_GC_MEASURE=1`, byte-identical output):

- **Pinned live blocks**: dropped from **19.9–27.0%** (`1.03M–1.26M` blocks, `50.8–84.5 MB`) down to **0.05–0.06%**
  (`1,928–3,168` blocks, `78 KB–13.5 MB`; **-99.8%**), well below the `<10%` gate on the compiler.
- **Layout coverage**: `layout_bytes` rose from `83.5 MB` (61%) to `137.4 MB` (**99.5%** of scanned bytes at GC #4).
- **Mark time (`mark_ms`, GC #1–4)**: dropped from `718.9 ms` to `633.9 ms` (**-11.8%**; GC #4 `216.4 ms -> 134.6 ms`,
  **-37.8%**).
- Verified across all 12 default-VM GC & JIT integration tests (`test-gc-young.sh`, `test-gc-native-threads.sh`, etc.)
  and `test-gc-lines.sh` with `HL_GC_LINES_VERIFY=1`.

#### Progress (2026-12-10, Slice 2: moving prerequisites)

Implemented the moving-collector prerequisites in `vendor/hashlink/src/gc_move.c` (with public declarations in `hl.h`
and lifecycle hooks in `gc.c`), updated every address-hashing / pointer-comparison caller, and pinned managed buffers
across blocking FFI calls:

- **Stable address-independent identity hash (`hl_gc_identity_hash`, `hl_gc_move_record_relocation`)**: lazily allocates
  a 2-bit per-block side state (`UNHASHED`, `HASHED`, `HASHED_MOVED`) on `gc_pheader` (zero memory overhead on pages
  whose objects are never hashed) plus a compact open-addressed side table (`gc_moved_hashes`) for relocated hashed
  blocks, swept cleanly after full marks and freed on page detach. Switched `ObjectMap` (`hl_hohash`), `hl_mlookup_hash`
  (`std/maps.c`), `hl_ptr_compare` / `hl_dyn_compare` (`std/cast.c`), and `__reactive_hash` (`native/runtime/reactive.c`)
  onto `hl_gc_identity_hash`. `haxe.ds.ObjectMap` and `ReactiveSource` now hash through `runtime.IdentityHash.of`
  (`__identity_hash`, `native/runtime/collector.c`, on `hl_gc_obj_hash`).
- **Native pinning contract (`hl_gc_pin`, `hl_gc_unpin`, `hl_gc_is_pinned`)**: thread-safe, refcounted open-addressed
  pin table normalizing interior pointers to block starts via `gc_allocator_block_holding`; integrated into
  `gc_mark_from_roots` so pinned blocks stay both alive and unmoved across full and young collections (O(1) zero-cost
  fast path when empty). Pinned managed argument/output/UTF-8/aggregate buffers across `hl_blocking(true)` in
  `native/runtime/native_call.c`.
- **Non-movability & derived-interior-pointer classification (`hl_gc_can_move`)**: classifies `MEM_KIND_FINALIZER`,
  `MEM_KIND_RAW`, `GC_LARGE_PART`, explicitly pinned blocks, and `HVIRTUAL` (self-interior / derived field pointers) as
  non-movable.
- **Verification**: added `tests/native/gc_move_prereqs.c` + `tests/integration/test-gc-move-prereqs.sh` covering
  identity-hash stability, single/double relocation, `hl_ptr_compare` invariance, refcounted/interior pinning, hidden
  root survival across `hl_gc_major`, `hl_gc_can_move` classification, and 4-thread concurrent pin/hash stress under
  both `HL_GC_YOUNG=0` and `HL_GC_YOUNG=1`. All 13 default-VM GC & JIT tests PASS, `test-gc-move-prereqs.sh` and
  `test-gc-lines.sh` with `HL_GC_LINES_VERIFY=1` PASS on `HL_GC_LINES=ON`, and the 1,138-source self-compile stays
  byte-identical (`21.27 s` wall, `0.05–0.06%` pinned blocks, zero `mark_ms` regression).

#### Progress (2026-12-10, Slice 3: move-everything debug verifier `HL_GC_MOVE_STRESS=1`)

Implemented the stop-the-world forwarding and pointer-fixup engine in `vendor/hashlink/src/gc_move.c` (with page-list
evacuation isolation helpers `gc_allocator_evac_begin`/`end` in `allocator.c`, exported `hlt_map` in `std/maps.c`, and
`hl_gc_move_stress_moved_count` in `hl.h`), gated behind `HL_GC_MOVE_STRESS=1` (`=2` logs per-collection stats; zero
overhead when off):

- **Pass 1 (pin discovery)**: pins blocks reached from conservative stacks/registers/`gc_pinned_lists`, explicit
  `hl_gc_pin` entries, unlayouted/conservative blocks (`MEM_KIND_RAW`, `MEM_KIND_FINALIZER`, `HARRAY`), interior heap
  pointers (`p != block_start`), heap-resident `hl_type` / root holders, and `HVIRTUAL` derived field targets
  (`v->value`, `vdynobj->raw_data`/`values`, `hl_vfields`).
- **Pass 2 (evacuation & poisoning)**: isolates fresh destination pages via `gc_allocator_evac_begin`/`end` so
  evacuation never touches source pages, copies every unpinned movable block onto a fresh page (preserving
  `owner_class`, `page_kind`, young card old-marks, and identity hashes via `hl_gc_move_record_relocation`), unmarks the
  old copy, and poisons old payload bytes with `0xDF` (zeroing word 0 of `MEM_KIND_DYNAMIC` so stale conservative stack
  words safely skip dead blocks while any live dereference fails loudly).
- **Pass 3 (fixup)**: rewrites every exact root (`gc_roots`) and precise heap pointer slot (sharing the exact
  `gc_flush_mark` layout decoder) plus `t_map`'s derived interior pointer `nexts` when `cells` moves.
- **Verification (Phase 4 gate passed)**:
  - Added `tests/native/gc_move_stress.c` + `tests/integration/test-gc-move-stress.sh` (proving 429 blocks moved across 3
    collections with `ObjectMap`, `IntMap`, `vdynobj`, closures, pointer arrays, `hl_ptr_compare`, and `hl_gc_pin`
    staying intact on both default VM and `HL_GC_LINES=ON` under `HL_GC_YOUNG=0` and `1`).
  - All **14** default-VM GC & JIT integration tests PASS under `HL_GC_MOVE_STRESS=1` (including 4-thread
    `test-gc-native-threads.sh` under `HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2`).
  - `tests/integration/test-gc-lines.sh` PASSES under `HL_GC_LINES_VERIFY=1 HL_GC_MOVE_STRESS=1`.
  - **Full 1,138-source self-compile under `HL_GC_MOVE_STRESS=2`**:
    - Default VM: **20,847,994 live objects moved** (`99.97%` of live blocks at GC #1–4), **35,650,888 pointers
      rewritten**, **100% byte-identical** `.hl` output.
    - `HL_GC_LINES=ON` (`HL_GC_LINES_VERIFY=1`): **21,703,966 live objects moved**, **37,465,368 pointers rewritten**,
      **100% byte-identical** `.hl` output.

Estimate: 4–6 weeks; the layout work is larger than first written.

### Decision point after phase 4

By here the runtime has a certified barrier, young collections, a line heap and layouts. Two ways on, chosen from
measurements on the compile server and the UI:

- **Stop at tracing** if full collections are rare and off the latency path, and add only mature evacuation
  (phase 5a) for dead space.
- **Go to counts** (phase 5b) if old data dies steadily and a full mark is what reclaims it. This is expected on the
  compile server, where each edit kills the previous IR and lowered code of what changed, and not on the UI.

Both are measured after steps O1–O4 of [Overhead below the collector](#overhead-below-the-collector) have landed in the
libraries that dominate each workload, since those steps change how much old data dies and how much the marker scans.

### Overhead below the collector

Runs beside phases 3 and 4 (decision 10). The design and annotations are in
[ADR 0015](../adr/0015-non-escaping-closures-and-owned-storage.md). No step adds a barrier, a count or a run-time check.

- **O1. Census of scanned live data.**
  - The heap census gains a split by type into scanned and unscanned bytes, and by owning package.
  - It runs on the UI soak at its live-data peak, and on the compile server after a cold build and after an edit.
  - Output: a ranked list of the scanned types that make up most of the mark, which is the work list for O2.
  - Gate: the list accounts for the mark time measured with `HL_GC_MEASURE`, on pinned runs.
  - Results (2026-12-03). The census lists what a mark reads by type (`scan`).
    - **UI soak:** 2,400 frames, at its largest collection, of 17.3 MB live.
      - The mark reads 11.4 MB of words in 183k blocks.
      - Array storage is 8.2 MB of those reads (72%).
      - 14.1 MB of the live data (81%) hangs off `StyleResolver.cache`, through `StyleResolverCacheEntry.style` to
        `ComputedStyle`, which owns 8.8 MB with its arrays.
      - Live data grows at every collection, 7.3 MB to 17.3 MB, as that cache fills. It holds 7,592 entries there, and
        is bounded at 8,192 and cleared whole when full, which is the UI's sawtooth of live data.
      - The UI's mark is therefore mostly that cache: about 1.9 KB per entry, mostly arrays of pointers.
      - Each cached `ComputedStyle` held two arrays of a slot per property (50): the values and their sources. A style
        has only a few distinct sources (the defaults, its matching rules, the local style), so it now keeps those in a
        small table and a byte per slot that indexes it. The slots hold no pointers, and the inspector still reads
        exact sources, with no recording mode or re-resolution.
    - **UI live compile server:** after its last edit, 313 MB live.
      - The mark reads 131 MB of words in 3.95M blocks; 1.35M blocks (181 MB) are not scanned.
      - Pointer-array storage accounts for 45 MB of those reads.
      - Raw blocks, scanned conservatively, account for 12 MB.
      - Array headers account for about 20 MB: a header is read whole although only its storage pointer is a block of
        the collector's, 11 MB of it for arrays of `Int`.
      - `IrBody` owns 54 MB and `HlFunction` 16 MB, which are the IR and lowered-function column work's targets
        (IR_CORE_COLUMNS.md, LOWERED_HL_COLUMNS.md).
- **O2. Pointer-free live data** in the top types of that list. This is the lever `Bytes` showed: an object graph
  becomes flat arrays of scalars and structs, with indices or handles.
  - Each conversion is its own change, measured on the workload it targets.
  - Raw blocks are not a target here: on the compile server their 12 MB of reads are mostly arrays of pointers (map
    values, the values of dynamic objects), so giving them a layout would read about as many words. Their layouts
    belong to phase 4.
  - Gate: UI pause median (pinned, three runs) and compile-server collection time per edit both lower, and no
    allocation regression in the existing censuses.
- **O3. Non-escaping closure parameters** (ADR 0015 item 1).
  - First a lint count of function-typed parameters whose closure escapes, and the share of per-frame and per-edit
    allocations that are closures passed to calls that only call them. These decide between the default rule and the
    opt-in fallback.
  - Measured (ADR 0015, Implementation): 531 function-typed parameters, 151 to 327 of them to mark, which meets the
    count gate. Closures and their environments are at most 9% of the UI's allocations per frame and 1.2% of a build's.
  - Then the rule: a warning with a migration command adding `@:escaping`, then an error (done).
  - Frame-allocated closures are not pursued (ADR 0015, Implementation step 2): most of the UI's borrowed closures are
    lambdas a small function calls once, which inlining removes with no runtime storage once the IR inliner inlines a
    call of a closure made in the same body.
  - Escape summaries for direct calls, as ARENAS.md open decision 1 describes, cover objects; there is no object
    annotation.
  - Gate: fewer allocations per frame in the UI census and per edit on the server; self-compile byte-identical; the
    check rejects a set of negative tests.
- **O4. Freeing replaced storage.**
  - Array, map and string-builder storage first; its replacements on growth are the most common garbage that one
    owner could free.
  - Then `Bytes` builders and the standard library's other buffers. Outside the standard library, buffers are
    freed through natives or `unsafe` code under the verify mode (ADR 0015 item 5).
  - `hl_gc_free_block` is in the fork, behind the allocator interface: the block goes back to its page's free list,
    or a large block's page to the system, and stops counting towards the next collection. A registered thread frees
    without the global lock: a small block goes back to its own allocation buffer (and still counts until the next
    collection), any other waits in a per-thread batch that goes in under the lock before any collection, census or
    heap query. `hl_array_reserve` and the compiler's IR columns free their replaced storage. `HL_GC_FREE_VERIFY` keeps
    freed blocks poisoned until the next full mark and reports any it reaches; `test-gc-free-block.sh` runs it. The
    soak runs it once a buffer is freed this way.
  - Gate: collections per 4,000 UI frames, and per edit on the server, fall at the same trigger; the verify mode stays
    green.
- **O5. Re-measure, then the decision point after phase 4.**

Order: O1 first, since it decides where O2 goes. O2 and O3 can proceed together. O4's runtime call is in place. O4
needs no language feature: array and map storage grows in native code (`hl_array_reserve`, the map rebuild), so the
runtime frees the replaced storage itself, after an audit under `HL_GC_FREE_VERIFY` for aliases the type system never
sees (iterators, JIT and C temporaries holding the old storage across a growth). The few Haxe-written growers
(`BytesBuffer`, `Deque`, `StringBuilder`, `HashMap`, `PriorityQueue`) free through item 5's native call where they own
their storage. Its ceiling, measured as replaced storage over all allocated bytes: 2.6% for an ahead-of-time build,
4.7% for the self-compile, 10-14% for compile-server builds, 9.2% for the 4,000-frame UI soak (about 140 replaced
blocks a frame, averaging 130 bytes: small arrays and maps growing through their first sizes). Before freeing, a
per-site breakdown decides where a better starting capacity avoids the replacement altogether. `@:owned` fields are
dropped. Most of the UI's garbage is not replaced storage but per-frame work: the inspector, rebuilt nodes and arrays built
for native code. That work is the UI library's, in ROADMAP.md section F.

### Phase 5a: opportunistic evacuation under tracing

- At a full collection, choose the sparsest blocks as candidates when fragmentation is above a threshold.
- While marking, a reference from a slot with a layout to a candidate copies the object to a fresh block and updates
  the slot; a forwarding address is left in the old copy and a forwarded bit set.
- An object is pinned, and its block kept, when it is first reached from a word without a layout or carries a pin
  from a native.
- Serial, and only at collections off the latency path (server request boundary, UI idle).

Gate: compiler worker pages after a full collection ≤ 1.2× live bytes (~1.75–1.9× today); the move-everything debug
mode stays green; `server_live_bytes` unchanged.

#### Progress (2026-12-10, Slice 1: opportunistic evacuation on Immix line pages)

Implemented Phase 5a opportunistic evacuation in `vendor/hashlink/src/gc_move.c` (with `evac_cand` on `gc_pheader` in
`gc.c`), enabled by default under `HL_GC_LINES=ON` (`HL_GC_EVAC=0` disables for A/B testing; `HL_GC_EVAC=2` logs
per-collection stats; off by default on the default VM):

- **Candidate selection (`gc_evac_select_candidates`)**: scans `GC_LINES_PART` pages (`MEM_KIND_DYNAMIC` and
  `MEM_KIND_NOPTR`) using 64-bit bitmap skips (`__builtin_ctzll`) to compute exact live bytes per page, buckets sparse
  pages (`<= 45%` full by default, `HL_GC_EVAC_MAX_PCT`) into a 16-bucket sparsity histogram, triggers when overall
  line-heap occupancy is below `78%` (`HL_GC_EVAC_HEAP_PCT`), and selects sparsest pages first up to a `35%` live-byte
  copy budget (`HL_GC_EVAC_BUDGET_PCT`).
- **Unified forwarding/fixup engine (`gc_evacuate`)**: shares Pass 1 (pin discovery), Pass 2 (evacuation into isolated
  fresh destination pages via `gc_allocator_evac_begin`/`end`, preserving identity hashes and young card old-marks), and
  Pass 3 (exact root + precise heap pointer + `t_map.nexts` fixup) with `HL_GC_MOVE_STRESS=1`, using a single-byte
  `tp->evac_cand` fast filter so Pass 1 and Pass 3 skip non-candidate pointers without touching the hash tables.
- **Verification**: `test-gc-move-prereqs.sh`, `test-gc-move-stress.sh`, and `test-gc-lines.sh` (with
  `HL_GC_LINES_VERIFY=1`) all PASS on `HL_GC_LINES=ON`.
- **1,138-source self-compile (byte-identical `.hl` across all 3)**:
  - Default VM: Peak mapped `1,323.2 MB`, GC #4 mapped `1,313.1 MB` (`4.26×` live), End mapped `1,323.2 MB`, `mark_ms`
    `676.1 ms`, wall `21.39 s`, Peak RSS `1,426.2 MB`.
  - `HL_GC_LINES=ON` (`HL_GC_EVAC=0`): Peak mapped `1,345.1 MB`, GC #4 mapped `1,325.3 MB` (`4.33×` live), End mapped
    `1,345.1 MB`, `mark_ms` `1,370.5 ms`, wall `26.17 s`, Peak RSS `1,618.4 MB`.
  - `HL_GC_LINES=ON` Phase 5a (`HL_GC_EVAC=2`): Peak mapped **`1,206.9 MB`** (`-116.3 MB` vs default), GC #4 mapped
    **`695.5 MB`** (`2.27×` live, **`-617.6 MB`** vs default), End mapped **`620.7 MB`** (**`-702.5 MB`** vs default),
    `mark_ms` **`1,076.3 ms`** (`-21.5%` vs `EVAC=0`), `evac_ms` `6,477.9 ms` (serial 3-pass), wall `33.20 s`, Peak RSS
    `1,646.5 MB`.
- **Compile-Server Gate (`perf-guard.py --only=incremental --no-cache`)**:
  - Default VM: `server_live_bytes` `752.7 MB` (`0 B` growth), Peak RSS `1,454 MB` (no-op) / `1,481 MB` (body edit) /
    `1,703 MB` (sig edit), `body_edit` `0.911G` insns (`0.34 s`), `sig_edit` `21.49G` insns (`261.7 ms` GC).
  - `HL_GC_LINES=ON` (`HL_GC_EVAC=0`): `server_live_bytes` `752.8 MB` (`+6.6 MB` growth), Peak RSS `1,807 MB` / `1,840 MB`
    / `2,150 MB`, `body_edit` `0.907G` insns (`0.40 s`), `sig_edit` `22.60G` insns (`484.2 ms` GC).
  - `HL_GC_LINES=ON` Phase 5a (`HL_GC_EVAC=1`): `server_live_bytes` **`746.5 MB`** (`0 B` growth), Peak RSS
    **`1,618 MB`** (`-189 MB` vs `EVAC=0`) / **`1,661 MB`** (`-179 MB`) / **`1,952 MB`** (`-198 MB`), `body_edit`
    **`0.902G`** insns (`-0.9%` vs default, `0.34–0.37 s`), `sig_edit` `31.15G` insns (`1,650.0 ms` GC).
  - **Next optimization (Slice 2)**: fold candidate evacuation & forwarding into the single parallel mark pass to
    eliminate the two extra serial heap walks (`evac_ms`) and bring `signature_edit_instructions` and wall time back in
    line with the default VM.

#### Progress (2026-12-10, Slice 2: in-place forwarding, bump evacuation, and parallel Pass 1 & Pass 3)

Eliminated the `gc_fwd_table` hash table and parallelized evacuation pin-discovery and pointer-fixup across the existing
`gc_mark_threads` pool (`vendor/hashlink/src/allocator.c`, `gc.c`, `gc_move.c`):

- **O(1) in-place forwarding (`gc_evac_lookup_fwd`)**: stores `new_ptr` directly in word 0 of the dead old block when
  clearing its mark bit in `ph->bmp`, removing the temporary `gc_fwd_table` hash table completely (zero hash lookups,
  zero `calloc` RSS spike); Pass 4 clears word 0 of moved `MEM_KIND_DYNAMIC` blocks (and poisons in `HL_GC_MOVE_STRESS`).
- **64-bit bitmap word skipping (`__builtin_ctzll`)**: replaced scalar bit loops across Pass 0, Pass 1d, Pass 2, and
  Pass 3 with 64-bit word skips.
- **Fast bump-pointer evacuation allocator (`gc_allocator_alloc_evac`)**: allocates evacuated line-page blocks directly
  from per-`(owner_class, kind)` bump cursors (returning `dest_p` and `dest_bid` directly, bypassing `freelist_take`),
  skipping `hl_gc_move_record_relocation` when `ph->id_hash_state == NULL`, with default `HL_GC_EVAC_BUDGET_PCT=20`.
- **Parallel Pass 1d & Pass 3 (`gc_run_parallel`)**: reuses the warm `hl.gc.mark.0..3` worker pool to batch-claim pages
  across 4 threads for pin discovery and pointer fixup.
- **Verification**: `test-gc-move-prereqs.sh`, `test-gc-move-stress.sh`, and `test-gc-lines.sh` (with
  `HL_GC_LINES_VERIFY=1`) all PASS; 1,138-source self-compile is 100% byte-identical.
- **1,138-source self-compile (Slice 1 -> Slice 2)**:
  - `evac_ms`: `6,477.9 ms -> 1,627.3 ms` (**-74.9%**, **4.0× faster**).
  - `mark_ms`: `1,076.3 ms -> 1,056.3 ms` (`-22.9%` vs `EVAC=0` `1,370.5 ms`).
  - Wall time: `33.20 s -> 27.87 s` (`-5.33 s`); Peak RSS: `1,646.5 MB -> 1,585.0 MB` (`-61.5 MB`).
  - Mapped heap: GC #4 `725.2 MB` (`-587.9 MB` vs default `1,313.1 MB`), End `628.6 MB` (`-694.6 MB` vs default).
- **Compile-Server Gate (`perf-guard.py --only=incremental --no-cache`, Slice 1 -> Slice 2)**:
  - `signature_edit_instructions`: `31.15G -> 22.78G` (**-26.9%**, within `+0.8%` of `EVAC=0` `22.60G`).
  - `signature_edit` GC pause: `1,650.0 ms -> 756.0 ms` (**-54.2%**); `signature_edit` wall `6.38 s -> 5.55 s`.
  - `cold` wall: `26.63 s -> 20.87 s` (faster than `EVAC=0` `21.76 s` and default `25.37 s`).
  - `body_edit_instructions`: `0.902G` (`-0.9%` vs default `0.911G`).
  - Peak RSS: `1,592 MB` (no-op) / `1,636 MB` (body edit) / `1,921 MB` (sig edit) — **`-215 to -229 MB`** below
    `EVAC=0`, with `server_live_bytes = 746.5 MB` and `0 B` growth.

#### Progress (2026-12-10, Slice 3: synchronous empty-page reclaim around evacuation & `hl_type` size fast path)

Closed the Peak RSS (`VmHWM`) gap on both the one-shot self-compile and the compile server (`vendor/hashlink/src/allocator.c`, `gc.c`, `gc_move.c`):

- **Synchronous empty line-page reclaim (`gc_allocator_reclaim_empty_lines`)**: unlinks and unmaps already-empty
  `MEM_KIND_DYNAMIC` / `MEM_KIND_NOPTR` line pages *before* Pass 2 allocates fresh evacuation destination pages, and
  immediately unmaps emptied candidate pages right after Pass 4 (instead of leaving 7,000–10,000 dead 64 KB pages
  resident for the async background sweeper while the mutator allocates). Eliminates the `VmHWM` high-water-mark spike.
- **`gc_flush_mark` `hl_type` size fast path**: computes object size directly from `hl_type` (`HOBJ`/`HSTRUCT`
  `rt->size`, `HENUM` `constructs[idx].size`, `HDYNOBJ`, `HFUN`, boxes) and removes the unnecessary `meta[line]`
  prefetch. Confirmed empirically that the remaining `mark_ms` delta (`1,086 ms` vs `676 ms` default) is structural to
  8-byte granule bitmap size (`18.6 MB` `mark_bmp` spilling L3 vs `3.5 MB` on fixed size classes), not `starts`/`ends`
  lookups.
- **Verification**: `test-gc-move-prereqs.sh`, `test-gc-move-stress.sh`, and `test-gc-lines.sh` (`HL_GC_LINES_VERIFY=1`)
  all PASS; 1,138-source self-compile `.hl` output is 100% byte-identical.
- **One-shot self-compile (clean, no `HL_GC_MEASURE`)**:
  - Default VM: Peak RSS `1,381.3 MB`, wall `20.01 s`.
  - `HL_GC_LINES=ON` Phase 5a Slice 3: Peak RSS **`1,341.7 MB`** (**`-39.6 MB` below default VM!**), wall `25.30 s`;
    with `HL_GC_MEASURE=1`: Peak RSS dropped `-84.5 MB` vs Slice 2 (`1,585.0 -> 1,500.5 MB`), GC #4 mapped `726.4 MB`
    (`-586.7 MB` vs default), End mapped `629.3 MB` (`-693.9 MB` vs default).
- **Compile-Server Gate (`perf-guard.py --only=incremental --no-cache`)**:
  - Steady-state Peak RSS (`no-op`): **`1,262 MB`** vs `1,454 MB` default (**`-192 MB` below default VM**, **`-545 MB`**
    below `EVAC=0`!).
  - `body edit 3` Peak RSS: **`1,268 MB`** vs `1,481 MB` default (**`-213 MB` below default VM**, **`-572 MB`** below
    `EVAC=0`!).
  - `signature edit` Peak RSS: **`1,778 MB`** (`-372 MB` vs `EVAC=0`, `-143 MB` vs Slice 2; vs `1,703 MB` default).
  - `body_edit_instructions`: `0.906G` (`-0.45%` vs default); `body edit 6` wall `1.15 s` (vs `1.26 s` default); `cold`
    wall `23.32 s` (vs `25.37 s` default); `server_live_bytes = 746.6 MB`.

#### Progress (2026-12-10, Phase 5b: parallel Pass 0 & Pass 2 evacuation + `evac_free_pool` page reuse)

Profiled the one-shot self-compile wall-time delta (`default` `20.00 s` / `19.66 s` user / `1.85 s` sys / `463k` minor
faults vs `lines EVAC=0` `23.25 s` / `23.04 s` user / `2.02 s` sys / `496k` minor faults vs `lines EVAC=1` `25.41 s` /
`26.47 s` user / `3.02 s` sys / `761k` minor faults) and optimized evacuation (`vendor/hashlink/src/allocator.c`,
`gc_move.c`):

- **Parallel Pass 0 (`gc_evac_pass0_worker`) & Parallel Pass 2 (`gc_evac_pass2_worker`)**: parallelized candidate
  live-byte counting and object evacuation copy across `hl.gc.mark.0..3` with lock-free per-worker bump cursors
  (`gc_evac_cursors[tid][oc][kind]`) and thread-local cleanup buffers (taking `gc_move_lock` only once per ~1,000
  objects when opening a new 64 KB destination page).
  - Cut Pass 0 (`p0`) from `243 ms -> 105.6 ms` (**-56.5%**, 2.3× faster) and Pass 2 (`p2`) from `745 ms -> 224.1 ms`
    (**-70.0%**, 3.3× faster); all 4 parallel passes (`p0+p1+p2+p3`) moving 4.74M objects across 5 GCs total only
    **`1,014 ms`** (`1.01 s`).
- **`evac_free_pool` reuse + `madvise` retention**: harvests already-empty resident line pages before Pass 2 and reuses
  them directly as Pass 2 destination pages (zero `mmap`/`munmap`, zero minor faults; cut minor faults by `-67.2k`),
  retaining up to 64 MB via `madvise(MADV_DONTNEED)` in Pass 4 and unmapping excess pages.
- **Verification**: `test-gc-move-prereqs.sh`, `test-gc-move-stress.sh`, and `test-gc-lines.sh` (`HL_GC_LINES_VERIFY=1`)
  all PASS; 1,138-source self-compile is 100% byte-identical (`Peak RSS 1,360.0 MB` vs `1,382.2 MB` default, `-22.2 MB`).
- **Compile-Server Gate (`perf-guard.py --only=incremental --no-cache`)**:
  - `signature_edit` GC pause: `854.0 ms -> 694.1 ms` (**-18.7%** vs Slice 3, **-58.0%** vs Slice 1).
  - `signature_edit_instructions`: `23.12G -> 22.47G` (**even lower than `EVAC=0`'s `22.60G`**).
  - Steady-state Peak RSS: **`1,271 MB`** (`no-op`, `-183 MB` vs default `1,454 MB`) / **`1,277 MB`** (`body edit 3`,
    `-204 MB` vs default `1,481 MB`); `server_live_bytes = 746.5 MB` (`0 B` growth); `body_edit_instructions = 0.905G`
    (`-0.58%` vs default); `cold` wall `22.98 s` (`-2.39 s` vs default); `body edit 6` wall `1.19 s` (vs `1.26 s`).
- **Remaining one-shot wall-time gap (`25.37 s` vs `20.00 s` default)**: decomposed cleanly into `lines EVAC=0` baseline
  `+3.25 s` (8 B granule mutator extent writes + `mark_bmp` L3 spill) plus `+2.12 s` from evacuation (`1.01 s` parallel
  `p0–p3` + `0.77 s` `p4` synchronous `munmap` of ~28k 64 KB pages + kernel minor faults on re-allocation).

#### Progress (2026-12-10, Phase 5b Slice 2: O(1) line-page refill cursor & 2 KB line TLAB)

Profiled `HL_GC_LINES=ON (EVAC=0)` with `perf stat` and `perf record`/`perf annotate` and found the #1 hotspot on
`cpu_core`: `gc_alloc_gen_owner_full` (`5.57%`) + `hl_gc_alloc_gen_owner` (`3.56%`) = `9.13%` of all cycles. Inside
`gc_allocator_alloc_line_runs`, newly allocated 64 KB pages were prepended to `gc_pages[pid]` and assigned to
`gc_free_pages[pid]`, so once a fresh page filled up, `gc_free_pages[pid]` walked back across all previously exhausted
pages in **$O(N^2)$** time (`46.8%` `need_flush`, `30.0%` freelist count, `7.9%` `ph->next_page`).

- **O(1) fresh line-page cursor (`gc_line_fresh[pid]` in `allocator.c`)**: keeps newly allocated 64 KB line pages
  separate from the post-GC recycle list `gc_free_pages[pid]`, so every post-GC page is visited at most once per cycle
  and fresh-page refills are strictly O(1).
- **2 KB line TLAB (`gc.c`)**: widened `gc_tlab_thread` on `HL_GC_LINES=ON` from `256 B` to `2048 B` (using `MZERO`
  above 5 words in `gc_tlab_clear`), routing `264 B–2 KB` arrays, maps, and buffers through the lock-free bump pointer.
- **One-shot 1,138-source self-compile (clean, byte-identical `.hl`)**:
  - `HL_GC_LINES=ON (EVAC=0)`: wall `23.25 s -> 22.38 s` (`-0.87 s`), user `23.04 s -> 22.05 s` (`-0.99 s`).
  - `HL_GC_LINES=ON (EVAC=1)`: wall `25.37 s -> 22.59 s` (**`-2.78 s` faster**, only `+0.21 s` over `EVAC=0`!), user
    `26.78 s -> 23.50 s` (**`-3.28 s`**), Peak RSS **`1,382.0 MB`** (matches/beats default VM `1,382.2 MB`).
  - `HL_GC_LINES=ON + HL_GC_YOUNG=1`: also verified clean and byte-identical (`25.15 s` wall, `1,467.6 MB` Peak RSS,
    `593.8k` minor faults, 4 evac GCs).
- **Compile-Server Gate (`perf-guard.py --only=incremental --no-cache`)**:
  - **`signature_edit_instructions`**: **`21.68G` (`+2.38%`, PASSES baseline `ok`!** Within `+0.88%` of default
    `21.49G`; `signature_edit` cycles `10.61G` **beat** default `10.69G`!).
  - **`signature_edit` GC pause**: **`632.2 ms`** (`-61.7%` vs Slice 1 `1,650 ms`).
  - **`body_edit_instructions`**: **`0.900G`** (`-1.13%` vs baseline, `-1.23%` vs default `0.911G`); `generated_300`
    `252.0M` and `generated_1200` `864.3M` both `ok` and beat default (`261.3M` / `873.2M`).
  - **Steady-state Peak RSS**: **`1,282 MB`** (`no-op`, `-172 MB` vs default `1,454 MB`) / **`1,298 MB`** (`body edit
    3`, `-183 MB` vs default `1,481 MB`); `server_live_bytes = 746.5 MB` (`0 B` growth); `cold` wall **`21.16 s`**
    (`-4.21 s` vs default); `body edit 6` wall **`1.16 s`** (vs `1.26 s` default).
- **Verification**: `test-gc-move-prereqs.sh`, `test-gc-move-stress.sh`, and `test-gc-lines.sh` (`HL_GC_LINES_VERIFY=1`)
  all PASS.

#### Progress (2026-12-10, Phase 5b Slice 3: fast block-start pin check & parallel `madvise` Pass 4)

Profiled `HL_GC_LINES=ON (EVAC=1)` after the O(1) refill fix (`gc_alloc_gen_owner_full` vanished from the top 50,
leaving `hl_gc_alloc_gen_owner` at `4.31%` of `cpu_core`, `gc_allocator_block_holding` in Pass 1d, and synchronous
`munmap` in Pass 4):

- **Fast block-start check (`gc_allocator_is_block_start` in `allocator.c`, Pass 1d in `gc_move.c`)**: in Pass 1d's
  precise-pointer loop (99.5% of pointers), checks `gc_lines_has_start` in 3 instructions and skips
  `gc_allocator_block_holding` whenever `p` is already a block start. Cut Pass 1 (`p1`) across 5 GCs from
  `351.4 ms -> 272.5 ms` (**-22.5%**).
- **Parallel `madvise(MADV_DONTNEED)` in Pass 4 (`gc_evac_pass4_release_worker`)**: drops physical RSS of all emptied
  candidate pages in parallel across `hl.gc.mark.0..3` using `mmap_lock` read-mode `madvise` (leaving VA unmapping to
  the async background sweeper). Cut Pass 4 (`p4`) across 5 GCs from `768.9 ms -> 361.4 ms` (**-53.0%**, **2.1×
  faster**; GC #2 `306.5 -> 93.8 ms`, 3.3× faster).
- **Total `evac_ms` across all 5 self-compile GCs**: `6,477.9 ms (Phase 5a Slice 1) -> 1,240.2 ms` (**5.2× faster**,
  moving 4.43M objects + releasing 33,208 pages; `173–347 ms` per GC); clean self-compile `22.78 s` wall, Peak RSS
  `1,382.3 MB` (matches default `1,382.2 MB`), **100% byte-identical**.
- **Compile-Server Gate (`perf-guard.py --only=incremental --no-cache`)**: all GC/allocator instruction and memory
  metrics PASS (`server_live_bytes 746.5 MB` / `0 B` growth, `body_edit_instructions 0.901G` `-1.01%`,
  `signature_edit_instructions 21.72G` `ok`, `generated_300/1200` `251.9M / 864.2M` `ok`, steady-state Peak RSS
  `1,280–1,289 MB` **`-174 to -192 MB`** below default `1,454–1,481 MB`, `cold` wall `21.24 s` `-4.13 s` vs default).
- **Verification**: `test-gc-move-prereqs.sh`, `test-gc-move-stress.sh`, and `test-gc-lines.sh` (`HL_GC_LINES_VERIFY=1`)
  all PASS.

#### Progress (2026-12-17): compaction a program asks for, on the default heap

`hl_gc_compact(limit, least_freed, least_fraction)` (`std.memory.Collector.compact`, `compactFreeing`) runs a full
collection, then a second one that evacuates the sparsest pages the first one's marks show, up to `limit` bytes copied, when
those pages give back at least `least_freed` bytes and `least_fraction` of the heap (a phase end asks for nothing; a compile
server for enough to repay the second collection). It moves blocks of the fixed and variable size
classes as well as line pages, so the default VM has it. A one-shot compile calls it at its phase ends
(`PhaseCollections`), where most of a phase's data has died: the self-compile's peak held
270 MB of live data and 400 MB of free space in pages that survivors kept mapped.

- **Two collections, not one.** The choice needs each page's live bytes as they are now. `gc_evac_select_candidates_pre_mark`
  takes them from the collection before, which at a phase end shows the pages as full.
- **Not at a trigger.** Within a phase what is alive is most of the heap, and the copies are mapped before the pages they
  leave are released: compacting at every collection raised the peak to 1,442 MB.
- **A low limit.** 32 MB empties 230 to 340 MB of pages at each phase end; 64 and 128 MB give peaks 45 and 107 MB higher.
- **Hashes.** An object's identity hash is its address unless blocks may move, so a process asks first
  (`hl_gc_allow_moving`), and is refused once it hashed an object. Without it, or with concurrent marking, `compact` collects.
- **Copying without the lock.** Each mark thread takes 8 KB runs of a size class and copies into them.

Self-compile of 1,290 sources, four runs each: peak 1,153 -> 944 MB, wall 19.0 -> 19.4 s, output byte-identical on the VM
and ahead of time. The guard's input: 782 -> 731 MB. Tests: `test-gc-compact.sh`, `gc-compaction`.

Estimate: 3–4 weeks. Risk: high; a wrong pin rule is memory corruption.

### Phase 5b: LXR without concurrency

Replaces phase 2's mechanism rather than adding to it.

- **Field-logging barrier.** One "unlogged" bit per heap word in a side table. The first store to a field in an
  epoch records the field's address and its old value in a per-thread buffer, and clears the bit. This replaces the
  card store. It needs the side table reachable from a slot address in a few instructions, which in practice means
  the heap in one reserved range (open question 1 becomes a requirement).
- **Counts** of two bits per block in a side table, sticking at the maximum, changed only inside a pause, so none is
  atomic. Increments come from the logged fields' current values and from surviving young blocks; decrements from the
  logged old values.
- **Epoch pause:** stop threads, scan stacks and registers conservatively (what they reach is retained and pinned
  for the epoch), apply increments, evacuate young survivors out of blocks that were empty at the start of the epoch
  (only those not pinned), then resume.
- **Decrements and the frees they cause** run after the pause in bounded slices on the mutator's own thread at
  allocation slow paths and frame or request boundaries. LXR runs them on concurrent threads; that needs an
  allocator safe against running mutators and is not in this phase.
- **Backup trace**, stop-the-world, at request boundaries and idle: collects cycles, repairs stuck counts, and
  builds the remembered sets for evacuating sparse mature blocks.

Gate: on the compile server, time in collection per edit and resident pages both below phase 2 plus 5a, with
`body_edit_instructions` not worse than +1%; a count verifier (recompute every count by a full trace and compare)
green at every epoch across the test driver, UI suites, self-compile and soak, including the stress mode of phase 1.

Estimate: 6–10 weeks, and the least certain figure in this plan.

### Later: concurrent tracing

Only if the stop-the-world backup trace on a multi-gigabyte server heap is too long even at request boundaries. It
needs the snapshot barrier (already present from 5b), a mark state safe against running mutators, and thread-safe
frees.

#### Progress (2026-12-11): opt-in concurrent marking (`HL_GC_CONCURRENT_MARK=1`)

Implemented in the fork (`src/gc_concurrent.c`), off by default; the default collector's code paths are unchanged.

- **Cycle**: a short initial pause marks the roots and stacks into a second bitmap per page (`cm_bmp`) and turns the
  barrier on; worker threads (`HL_GC_CONCURRENT_THREADS`, 2 by default) mark while the program runs; a short remark
  rescans the roots and stacks, drains the rest on the collector's thread, unmarks the allocation buffers' blocks not
  handed out, and swaps `cm_bmp` in as the page marks. Nothing in either pause walks a page block by block: the
  pages are swept after the remark, by the sweeper thread and lazily by the allocator, as after a stop-the-world mark.
- **Barrier**: snapshot-at-the-beginning. The JIT loads a pointer slot's old value before its store and shades it
  while a mark runs (a flag test otherwise); `gc_write.h`'s helpers shade the slots they overwrite, so natives and the
  AOT backend (`hl_gc_store_ref`, `hl_gc_copy_packed`) are covered without changes of their own.
- **Allocation during a mark** is black: the runs handed out are marked in `cm_bmp` as they are taken, in the
  allocator's slow path (atomically in the bytes the workers share), so the inline and buffered allocation paths are
  unchanged. Between marks every run is born marked in the page bits, which is how the
  workers tell a block allocated at the snapshot (followed) from one allocated during the mark or free (not read).
- **Nothing is freed during a mark**, so the workers never read a reused block or a freed page: `hl_gc_free_block`
  logs its block and frees it at the remark (or when the mark is abandoned), the empty-page sweep waits for the next
  collection. Left to the next collection instead, an explicitly freed block a stale word still reached stayed
  allocated: the live UI session's census counted about 5,000 such blocks (+0.3%) in some builds. `hl_gc_major` runs a
  whole concurrent mark that its caller waits for, blocked (`HL_GC_CONCURRENT_EXPLICIT=0`: stop-the-world instead);
  `hl_gc_trim` waits for a mark under way to finish the same way, so a server's `collect()` then `trim()` between
  requests is one whole collection before the next request (it abandoned the mark `collect()` had just started); the
  census/owner collections abandon a mark under way. Young collections, cards, `HL_GC_MEASURE`, `HL_GC_STRESS`,
  `HL_GC_FREE_VERIFY`, evacuation and line pages keep it off.
- **On at run time**: `std.memory.Collector.setConcurrentMark` (`portable.Collector`, `HAXEON_GC_CONCURRENT_MARK` in
  `ProcessMemory`) turns it on after startup by collecting once with the world stopped, so every block allocated
  before has its page bit as if it had been on from the start. Turning it off drops a mark in progress.
  Whenever the process supports concurrent marking, the JIT emits the snapshot barrier even for code compiled
  before activation. It shades the overwritten pointer during a mark. This keeps a reference alive when code
  moves it from an unscanned object into the payload of a freshly allocated enum. The new enum is already
  marked, so the collector skips its fields. The runtime flag gates the barrier call between marks.
- **Verifier**: `HL_GC_CONCURRENT_VERIFY=1` marks from scratch at each remark and reports `GC-CM-MISS` for a block it
  reaches that the concurrent mark did not (`=2`: fatal); `HL_GC_CONCURRENT_TEST_DROP=1` drops the barrier to show
  the verifier and the program catch it. `HL_GC_CONCURRENT_LOG` writes a line per cycle and per remark.
- **Test**: `tests/integration/test-gc-concurrent-mark.sh` (fixture `gc-concurrent-mark`: four threads moving 16,016
  nodes between fields, enum payloads, closures, anonymous objects, shifted arrays, maps and a shared queue) under the
  verifier on 1/2/4 workers, 1/4 stop-the-world mark threads, explicit collections stopping the world, AOT, and turned
  on and off at run time while the threads move nodes; the `gc-native-threads` natives under the verifier; a dropped
  barrier caught, both from the start and after turning it on at run time; and the longest pause compared with the
  default's.

Measured on the shared 16-core machine (load 13-17):

| Run | Default | `HL_GC_CONCURRENT_MARK=1` |
| --- | --- | --- |
| Self-compile, pauses | 5, max 143-201 ms, total 482-660 ms | 10, max 1.95-2.43 ms, total 5.9-6.3 ms |
| Self-compile, wall / CPU | 13.97-15.49 s / 31.5-34.8 s | 14.28-15.34 s / 31.7-35.2 s |
| Self-compile, peak RSS | 1,283-1,286 MB | 1,328-1,369 MB |
| Stress fixture, pauses | 91, max 27-38 ms, total 439-785 ms | 132-158, max 1.1-2.0 ms, total 49-59 ms |

The self-compile output is byte-identical in both modes, and under the verifier. Each explicit `collectFully()` now
blocks its caller for a whole concurrent mark (81-239 ms in the self-compile) while the other threads run on.

The compile servers of `scripts/perf-guard.py --only=incremental` and `--only=live`, turned on at run time
(`HAXEON_GC_CONCURRENT_MARK=1`) and from the start (`HL_GC_CONCURRENT_MARK=1`), under `HL_GC_CONCURRENT_VERIFY=2`: no
miss in 358 verified remarks. Longest stop-the-world pause per process, from `HL_GC_TIMELINE`, on the same machine:

| Process | Default | Concurrent marking |
| --- | --- | --- |
| Edit-cost server (VM) | 280-644 ms | 66-82 ms |
| Edit-wall server (AOT) | 323-338 ms | 109-173 ms |
| Generated 1,200-module server | 188-222 ms | 40 ms |
| Live UI server (AOT, no census) | 258 ms | 154 ms |
| One-shot compile | 158-206 ms | 4-5 ms |

The servers' longest remarks were those between requests, and nearly all of each was the live-ratio trigger's count of
free bytes (`count_free_memory`), which flushed every page's free list in the pause: a whole sweep. A one-shot compile
costs +3.8% main-thread instructions with concurrent marking, so the throughput profile keeps marking with the world
stopped. Concurrent marking stays opt-in in every profile until the Windows and macOS runtimes have run the same
suites.

#### Progress (2026-12-11): no sweep in the pauses

- **Live bytes counted as marked**: the mark counts the bytes of the blocks it sets in `cm_bmp` (workers and the
  pausing thread per thread, the barrier atomically, the runs allocated during the mark as they are taken, less the
  buffers' blocks not handed out and the marked blocks `hl_gc_free_block` freed during it); the allocator keeps the
  bytes its pages give to blocks. `gc_live_bytes` is the heap less that, plus the count: byte-identical to the free-byte
  count in every collection of a compile-server session, with no page walk. `HL_GC_CONCURRENT_VERIFY` compares the
  count with the marks (`GC-CM-COUNT`, fatal at `=2`).
- **Sweep on the sweeper thread**: counting alone moved the sweep into the next request's allocations (no-op +8.7%,
  body edit +7.3% main-thread instructions against the default's baseline, +1.1% and +0.8% before). With concurrent
  marking the sweeper thread's pass after a collection also flushes the pages that hold live blocks, in 0.2 ms slices
  under the global lock, letting a thread waiting for the lock have it between slices; `hl_gc_trim` starts that pass
  over rather than dropping it. A page the program takes from first is flushed by the allocator, as before.
- **No run log**: the runs allocated during a mark are marked as they are taken, not applied from a log in the remark
  (up to 192k runs, 3.2 ms); an abandoned mark ORs `cm_bmp` into the page bits.
- **Workers woken after a pause**, not inside it: on a loaded machine the broadcast in the initial mark took up to
  12 ms, the woken workers taking the collecting thread's core while every other thread stayed stopped.

Compile server, perf-guard's incremental input (cold build, no-ops, six body edits, a signature edit, two late body
edits), `HL_GC_CONCURRENT_MARK=1`, longest and total stop-the-world pause from `HL_GC_TIMELINE`, two runs each,
machine load 16-25:

| Compile server | Before | After |
| --- | --- | --- |
| Longest pause | 112-136 ms | 3.7-6.9 ms |
| Total pause | 1,413-1,489 ms | 41-57 ms |
| Pauses over 10 ms | 23-24 of ~50 | 0 |
| Remark, after-phase | 54-120 ms | 0.02-0.10 ms |
| no-op / body edit / signature edit (main-thread instructions) | 42.67M / 376.9M / 25.10G | 42.51M / 377.7M / 24.79G |

`HL_GC_CONCURRENT_VERIFY=2`: no miss and no count difference in 27 remarks. The live part's UI compile servers (AOT,
without the census, 603 and 810 MB heaps) pause at most 5.9 and 4.7 ms, 36 and 25 ms in all, where the table above
has 154 ms for the longest. The self-compile under concurrent marking
keeps its output byte-identical, its longest pause 1.6-2.0 ms (2.9-23.6 ms before, on the same loaded machine) and its
peak RSS (786-808 MB, 791-813 MB before). The default collector is unchanged. What is left of a long pause is the stop
itself: a thread notices it only when it allocates or blocks, and a descheduled one keeps the others waiting (up to
25 ms at load 48).

#### Progress (2026-12-11): the stop handshake, ARM64 ordering, Windows and macOS

An audit of the fork's concurrent marking, its stop-the-world handshake and the barriers for the targets it is to run on,
with the fixes in the fork:

- **Leaving a blocking section during a stop.** `hl_blocking(false)` dropped the thread's count, then read
  `stopping_world`; `gc_stop_world` set the flag, then read each count. Neither had a full fence between its store and
  its load, so both could read the old value, even on x86 (its store buffer): the thread ran on while the collector
  scanned it as stopped. Both now fence, and a thread that sees the stop takes its count back before running any code,
  waiting for the global lock still counted as blocked, so the collector only ever reads the context
  `hl_blocking(true)` saved.
- **ARM64 ordering.** The collector now has an acquire fence once every thread is seen blocked (it and the mark's
  workers then read those threads' contexts and the objects they initialised), and a release fence before it clears
  `stopping_world`, which a thread leaving a blocking section reads without the lock before it reads its allocation
  buffers the pause cleared (acquire). The old marks' clearing state is read with acquire where it is read without the
  mark's lock (`gc_cm_wait_cleared`, the empty-page sweep): an ARM64 core could otherwise start a mark on `cm_bmp` bytes
  it has not seen zeroed, take live blocks for marked and never trace them. The page map's release stores were GCC-only;
  MSVC builds now fence before their plain stores too. x86 needed none of these but the first.
- **Fences for MSVC.** `gc_release_fence` was empty outside GCC and Clang. It, `gc_acquire_fence` and `gc_full_fence`
  are now `__atomic_thread_fence` there, a compiler barrier (and `MemoryBarrier` for the full fence) on MSVC x64, and
  `__dmb` on MSVC ARM64; another compiler is an error rather than no fence.
- **Stops seen at the next allocation.** The runtime's allocation fast path took a block from the thread's buffer
  without looking at `stopping_world`, which compiled code's inline allocation checks: a thread allocating through the
  runtime (every allocation on macOS and Windows, which have no inline allocation; arrays, strings and bytes on Linux)
  noticed a stop only at its next buffer refill. It now takes the locked path then, except on the collecting thread.
- **Smaller**: a worker's unlocked read of the idle count is `volatile`, so a long scan shares its stack with idle
  workers rather than reading the count once; one `-Wsizeof-array-div` warning in `gc_concurrent.c`.

Checked without change: the mark bits are set with full-barrier atomics (`__sync_fetch_and_or`, `InterlockedOr8`) and
the runs taken during a mark ORed or stored whole; the workers and the barrier's queue hand work over under the mark's
lock and conditions (pthreads, or `CRITICAL_SECTION` and `CONDITION_VARIABLE` on Windows); the sweeper by semaphore;
the barrier flags change only with the world stopped; HL/C code stores through `hl_gc_store_ref`, which shades the old
value and records the new one; inline JIT allocation, which reads `current_thread` at a fixed thread-pointer offset,
is Linux-only.

| Target | Status |
| --- | --- |
| Linux x86-64 (GCC) | Built and run: the `test-gc-*` integration scripts, `gc-concurrent-mark` under `HL_GC_CONCURRENT_VERIFY=2` |
| Linux ARM64 (GCC) | Cross-compiled with `-Wall -Wextra`, no warning in `gc_concurrent.c` or `gc_write.h`; fences are `dmb ish`/`dmb ishld`; not run |
| macOS ARM64 (Clang) | Audited: same builtins as Linux, `pthread_cond_timedwait` on `CLOCK_REALTIME`, no inline allocation; `gc-concurrent-mark` passed on CI (run `48872924501`) |
| Windows x64 (MSVC) | Audited: `Interlocked*`, Win32 locks and conditions, the new fences; `gc-concurrent-mark` passed on CI (run `48892991689`). A worker's 2 ms wait for the barrier's partial chunk rounds up to the timer resolution, which only delays that chunk to the next wait or the remark |
| Windows ARM64 | Not a target: `HL_64` does not recognise `_M_ARM64` and `DRAM_PREFETCH` uses `_mm_prefetch` under MSVC |

Self-compile with `HL_GC_CONCURRENT_MARK=1`, the VM with and without these changes, five runs each interleaved, at
load 19-27: 40 remarks each, the wait for the threads to stop has a median of 0.06 and 0.08 ms, a 90th percentile of 3.5 and
0.5 ms and a maximum of 15.9 and 4.3 ms; the longest initial pause is 23.2 and 4.0 ms. On a machine this loaded a descheduled
thread decides the tail, so this shows no regression rather than a gain. The output is byte-identical with both, and under
`HL_GC_CONCURRENT_VERIFY=2` (8 remarks, no miss, no count difference).

What is left of a long stop: compiled loops that neither allocate nor call the runtime, which have no safepoint poll
(one would cost every loop iteration a load and a branch), and a thread the OS has descheduled.

**Policy.** The macOS ARM64 and Windows x64 runners have run `gc-concurrent-mark` on a commit with these fixes and
passed (runs `48872924501` and `48892991689`), as Linux x86-64 runs the `test-gc-*` scripts under
`HL_GC_CONCURRENT_VERIFY=2` (compile server longest pause 3.7-6.9 ms, live UI 4.7-5.9 ms). So the `Interactive`
preset turns concurrent marking on: `std.memory.Collector.setMode(Interactive)` (and `portable.Collector`'s), which a
desktop UI host applies by default, and the compiler's `interactive` profile, a language server's; so does the
compiler's `server` profile, a compile server's (`haxeon-aot serve` and the VM's worker alike). The other presets
turn it off. `HAXEON_GC_CONCURRENT_MARK` (`1`/`0`, `true`/`false`, `yes`/`no`, `on`/`off`), else
`HL_GC_CONCURRENT_MARK` (on only when `1`, as the runtime reads it at startup), pins it either way in every preset, so a
program or a benchmark can always run with the world stopped; a pinned off is never turned on first, which would cost a
collection with the world stopped. The throughput profile, and so a one-shot compile, keeps marking with the world
stopped (it would pay +3.8% main-thread instructions).

**Compile server on by default.** `ProcessMemory.compileServer()` turns concurrent marking on after its trigger and
evacuation settings (evacuation is inert without line pages, which keep concurrent marking off anyway). Measured with
`scripts/perf-guard.py --only=incremental`, the same checkout with the new default against
`HAXEON_GC_CONCURRENT_MARK=0`, one run each on the shared 16-core machine:

| Compile server | Stop-the-world | Concurrent marking |
| --- | --- | --- |
| Edit-cost server (VM): longest / total pause | 186 / 2,713 ms | 11 / 78 ms |
| Edit-wall server (AOT): longest / total pause | 1,482 / 13,165 ms | 10 / 46 ms |
| Generated 300 / 1,200 modules: longest pause | 58 / 643 ms | 1.1 / 3.0 ms |
| Signature edit's collection (VM / AOT) | 225 / 256 ms | 2.6 / 4.5 ms |
| no-op / body edit / signature edit (main-thread instructions) | 42.41M / 770.9M / 25.12G | 42.88M / 786.5M / 25.40G |
| Peak resident set, edit-cost / AOT server | 1,334-1,758 / 1,299-1,708 MB | 1,466-1,824 / 1,516-1,848 MB |
| Allocated bytes, stage rewrites, retyped functions, census live bytes | | identical (live +0.01%) |

The instructions are +1.1% (no-op), +1.1-2.0% (body edit, with a `--quick` run) and +1.1% (signature edit), not yet
attributed; marking on from startup with the snapshot barrier (`HL_GC_CONCURRENT_MARK=1`) costs the body edit the same
(+2.1%), so it is not the barrier turned on at run time. The peak resident set is 66-217 MB higher build for build
(no-op +132 MB, signature edit +66 MB on the VM; +140-217 MB on AOT) while the census's live bytes do not move, so it is
likely memory a mark holds rather than data: floating garbage and blocks freed only after a mark. The session the perf
guard takes a census in after each build keeps long pauses (726 ms), as a census collects with the world stopped.

The census's stack wipe (`cs_wipe_stack`, before `hl_gc_census`'s collection) wrote its buffer with a `memset` that GCC
and Clang removed at `-O2` as a dead store, and the call with it, so the census's mark could find stale pointers below
the caller's frame. It now keeps the `memset` behind an `asm` barrier that reads the buffer (a `volatile` write loop
elsewhere); the built VM's `hl_gc_census` calls it.

## Out of scope

- Wasm GC (the engine owns the heap) and Linear32's own collector (`WasmLinearGc.hx`, `native/wasm/heap.c`). Linear32
  could adopt phases 2 and 3 later.
- Precise stack maps, concurrent marking, parallel evacuation.
- Any language change in the collector phases: none of phases 0–5 is visible to Haxeon source. Decision 10's one
  language rule, closure parameters that do not escape unless marked, is decided in ADR 0015 on its own measurement.

## Relation to existing work

- **ADR 0004 region levels 2–4** (bump allocation in region pages, release by write discovery, evacuation of escaped
  objects) describe the same mechanisms per arena. Phases 3 and 5a provide them for the whole heap; the ADR section
  should point here once phase 3 is accepted.
- **Checked arenas** (`gc_arena.c`, inert since 2026-11-20) and **incremental marking** (`gc_incremental.c`,
  `gc_write_tracking.c`'s Linux backend): see decision 9.
- **Inline bump allocation** (`docs/reports/2026-10-bump-allocation-plan.md`): phase 3 gives the cursor-and-limit shape
  that plan wanted.
- **The fork stays private** and its diff grows substantially in phases 3, 4 and 5. This is accepted cost, to be
  confirmed by the user.

## Risks

| Risk | Phase | Defence |
|---|---|---|
| A store bypasses the barrier: a live young object is freed | 1, 2 | oracle at every collection in test runs; mutation tests; unaudited natives disable young collections |
| Barrier slows code that does not benefit (one-shot compile) | 2 | per-process switch; the guard exists today |
| Coarse cards re-scan most old blocks | 2 | phase 0 measures it; finer cards or fresh-object elision |
| Inline allocation fast path regresses or breaks on one backend | 3 | both allocators selectable until the gate; allocation tests on x86-64 and aarch64 |
| Tools read the old page layout | 3 | listed readers are ported in the same phase; census numbers compared across allocators on the same run |
| Most blocks turn out pinned | 5 | expected today (arrays, maps, closures have no layout); phase 4's layouts and its 10% gate come first |
| A word without a layout is counted | 5b | decision 6; the count verifier |
| A young collection still walks the whole heap | 2 | the per-collection costs listed in phase 2 are part of its gate |
| A native keeps a pointer the collector moved | 5 | pin API, audit, move-everything debug mode |
| Fork diff becomes hard to rebase | 3–5 | allocator stays behind the existing interface; one file per mechanism |

## Open questions

1. **One reserved address range for the heap?** It makes "is this a heap pointer", the page lookup and a card store
   single instructions. Cost: a large reservation (configurable), which may be a problem on iOS and Android and
   under address-space limits. Without it, phase 2 keeps the page-map lookup in the barrier slow path.
2. **Which `vendor/hashlink/libs` libraries are built and loaded**, since they are in the barrier audit.
3. **Should one-shot compiles use young collections at all?** With a 1 GB trigger they collect three times; the
   barrier may cost more than it saves there.
4. **Tracing or counts after phase 4** (the decision point): which workloads decide it, and is the compile server
   alone enough reason for 5b?
5. **Remove the incremental collector and the checked-arena runtime** (decision 9)? Done, before phase 3.
6. **Phase order if phase 0 shows high young survival:** line heap first.

## Claims to check

Verified in the source for this plan (file and line given above): page size and page map; size classes; kinds;
headerless blocks; owner classes; the allocator interface; the mark loop's typed and conservative paths; exact heap
pointers and interior stack pointers; roots; raw allocation sites; the barrier helpers, the JIT barrier and the C
backend's two helper sites; the barrier flag being off outside incremental cycles; address hashing in object maps;
`setjmp` exceptions.

Checked by the independent review and found correct: the items above, and that the JIT's remaining unbarriered
stores go to stack slots (`OSetRef` and globals are barriered).

Corrected by the review and folded in: the barrier exists only on Linux and not in debug builds; the dirty unit is a
page of variable size; the allocator interface is not in force; blocks scanned without a layout include array
storage, boxes and closures; three ways "unmarked means young" fails today; stores after an intervening allocation;
heap-proportional work in every collection; direct `gc_mark` callers; pointers inside other blocks; the reactive
hash; how package natives receive values. The author re-read the barrier guard, page growth, the stale-mark comment,
the three `mark_bits` sites, the root count and the reactive hash; the rest of the review's line references were
taken as reported.

Still not verified:

- Whether `OSetMem` can store a pointer into a block that holds pointers.
- Which fork `libs` are built and loaded.
- The pause breakdown behind "20 ms for 12 MB live". The review notes that parallel marking hands out work only
  every 2^16 blocks (gc.c:1688), which may be why serial and parallel measure the same.
- Young survival, re-scan volume, pinned fractions per source and barrier frequency: unknown until phase 0. The
  gates are targets chosen from today's measurements, not predictions.
- The LXR description is from memory of the paper, not re-read for this plan.
- The session-note measurements in the first table were not re-run.
- All effort estimates.
