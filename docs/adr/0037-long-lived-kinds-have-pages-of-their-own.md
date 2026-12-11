# 37. Long-lived kinds have pages of their own

Date: 2026-12-08

## Status

Accepted, and built (*As built*, below).

## Context

The collector does not move objects: a page keeps a block until it dies, and a page goes back to the system only when
every block on it has died. A cold build's resident memory peaks at a collection's survivors plus what is allocated
before the next collection, with the pages the survivors keep mapped.

Typing allocates its results (typed expressions and statements, the syntax nodes it reads, spans, types) into the same
pages as its scratch, interleaved, as both come from the same size classes. When a collection frees the scratch, the
survivors stay scattered over those pages: on the frozen self-compile after typing, the 32- and 40-byte classes hold
about 330 MB of pages for 137 MB of live data. A later phase's allocations reuse that free space only when they need the
same size class and kind; the IR's pointer-free blocks cannot, so publication maps new pages.

Measured 2026-12-08 on the frozen self-compile, resident peak with the census of pages only
(`HL_GC_CENSUS_PAGES_ONLY=1`; the per-type census's own tables inflate the peak):

| survivors at a collection | after typing | after tables |
|---|---|---|
| live | 352 MB | 338 MB |
| pointer-free blocks and bytes | 101 MB | 170 MB |
| arrays | 75 MB | 50 MB |
| typed classes, enums and records | 143 MB | 97 MB |

An experiment gave chosen types pages of their own through the fork's owner classes (a type's `gc_owner`, which today
only hot-reloaded modules set), two runs each, the output byte-identical in every run:

| groups | peak |
|---|---|
| none | 1279 / 1278 MB |
| eight, one per type | 1229 / 1228 MB |
| two: syntax (`AstExpression`, `AstStatement`, `SourceSpan`) and typed tree (`TypedExpression`, `TypedExpressionKind`, `TypedStatement`, `TypedLocal`, `CompilerType`) | 1232 / 1231 MB |
| three: syntax, typed tree, and spans with types | 1229 / 1230 MB |

Resident memory after the backend fell from 1130 to 958 MB, and wall time did not rise. Pages come back whole when
everything on them dies together, which is a property of a lifetime, not of a type: three lifetime groups do as well as
eight types, with three page classes instead of eight.

Considered and not chosen:

- **Giving back the free 4 KB pages inside pages in use** (`madvise` on runs no live block touches; 150–260 MB at each
  collection). It lowers resident memory only until allocation refills the runs, and leaves the scatter in place.
- **A moving collector.** It solves this in general and is planned (`COLLECTOR_PLAN.md`, phase 5a, opportunistic
  evacuation over the line heap of phase 3), behind phases 1 to 4 and a decision point. Lifetime groups do not compete
  with it: the line heap keeps one owner class per block, and evacuation has less to move when lifetimes are already
  apart.
- **Groups inferred from profiles.** Not deterministic, and not visible in the source. The census can suggest which
  kinds to mark; the marks are written by hand.
- **A flag in the core `.hl` format.** A lifetime group is a placement hint, which a VM may ignore without changing what
  the program does; it does not belong in the core format.

## Decision

1. **A declaration names its lifetime group.** `@:lifetime(syntax) enum AstExpression`, `@:lifetime(typed) class
   TypedExpression`: the instances of the type live about as long as the others in the group, so they are kept in pages
   of the group's own. It is a placement hint, not a lifetime the compiler checks: a wrong one costs memory, never
   correctness. Stock Haxe ignores the metadata. A type is given a group when its instances are small, numerous, and
   outlive the function that makes them; this ADR's groups are `syntax`, `typed` and `shared` (spans, types).
2. **The rules are fixed.** A subclass does not inherit its parent's group: it is marked itself, or has none. A generic
   type's instantiations share the declaration's group. A program has at most 8 groups; a ninth is a compile error, not
   a silent shared class.
3. **Only the object is placed.** The arrays, strings and closures it holds stay in the general pages.
4. **The output carries the groups as an optional section** of the `.hl` file: group names and the types in each. A VM
   that does not know the section ignores it; the core format does not change. Wasm has no use for it and writes none.
5. **The VM gives each group its own page class**, from a pool apart from the owner classes of hot-reloaded modules:
   groups are never retired, and are not counted for a module's reclamation. When a type of a hot-reloaded module also
   names a group, the module's owner class wins, as its retirement depends on its live blocks.
6. **Both allocation paths honour the groups.** The JIT bakes a type's slot when the module loads, after the section is
   read; the C backend's inline allocation (`hlc_new`) writes the group into its type setup, so `haxeon-aot`, the
   compiler people run, gets them too.
7. **The census reports each group**: pages mapped and bytes live. A type in a group that is also used as scratch
   fragments the group's pages again, and shows there.

## Consequences

- The typed and syntax trees no longer pin typing's scratch pages: those empty out at collections and go back whole, so
  later phases reuse them in any size class and kind. Measured upper bound today: peak 1279 → about 1230 MB.
- Three page classes more, each with its allocation buffers per thread and a partly filled page per size class.
- A type in the wrong group (short-lived, or also used as scratch) costs pages, and the census of groups shows it.
- `ARENAS.md` rule 6 ("long-lived kinds have type homes in the global arena") is met without arenas, whose runtime was
  removed; this ADR calls those homes lifetime groups.

## Steps

1. VM: a page class per lifetime group, the optional section, the census of groups; hot-reload owners win.
2. Compiler: `@:lifetime` on declarations, checked (rules of decision 2), written into the section; the C backend's type
   setup.
3. Mark the three groups' kinds; measure the peak (pages-only census), the census of groups, wall and instructions on
   the self-compile, and the AOT compiler's peak.

## As built

- **VM** (the fork): lifetime groups take 8 page classes after the overflow class, with allocation buffers of their own
  (`GC_LIFETIME_FIRST`); a group's owner is a token whose address gives its class (`hl_gc_lifetime`). The loader reads
  section kind 4 (`hl_code_read_lifetimes`: the dense reader, and the linker as a section's sub-section with local
  indices) before `module_init_prepare`, which gives a type its group unless its module owns it. The census prints
  `census gcN lifetime NAME mapped … live …`.
- **Compiler**: the rules are checked when the semantic program is made (`LifetimeGroups.of`, on every target and in
  analysis); the frontend hands the table to the session, as the semantic program is released before the backend.
  A generic class's specialization finds its group by its name (`LifetimeGroups.groupOf`), so a warm build gives it the
  same group as a cold one. `HlCode.assignLifetimes` names each object, struct and enum's group, and the dense writer,
  the section writer and the C backend's image write the section (`docs/internals/HLB_DEBUG_SECTIONS.md`).
- **Marked**:
  - Initially (`AstExpression`, `AstStatement` in `syntax`; `TypedExpression`, `TypedExpressionKind`, `TypedStatement`,
    `TypedLocal` in `typed`; `SourceSpan`, `CompilerType` in `shared`).
  - Current:
    - `syntax`: `AstExpression`, `AstStatement`, `AstBody`, `AstBodyCatch`, `AstBodySwitchCase`,
      `AstBodySwitchExprCase`, `AstBodyArgument`, `AstBodyLambda`, `AstBodyCold`.
    - `typed`: `TypedExpression`, `TypedExpressionKind`, `TypedExpressionExtra`, `TypedStatement`, `TypedLocal`,
      `ParameterOperation`, `TypedSwitchStep`, `TypedCatchSubject`, `TypedBody`, `TypedBodyExtra`, `TypedBodyCatch`,
      `TypedBodyCapture`, `TypedBodySwitchCase`, `TypedBodySwitchExprCase`, `TypedBodySwitchPredicate`,
      `TypedBodySwitchArrayElement`, `TypedBodySwitchArm`, `TypedBodyCold`, `BodyResolution`, `TypingOutput`,
      `HelperRequest`, `HelperRequests`, `UnitRecords`, `ClosureConversion`.
    - `permanent`: `@:processWide` interned tables `IrSymbol`, `SourceAnchor`, `DeclarationId`.

Measured on the frozen self-compile, census of pages only, output byte-identical: peak 1278 → 1230 MB, as the experiment
gave. Each group at collection 2, at the end of typing:

| group | mapped | live |
|---|---|---|
| syntax | 82.9 MB | 51.4 MB |
| typed | 75.9 MB | 59.6 MB |
| shared | 59.1 MB | 23.2 MB |

The syntax group's pages go back by collection 3 (9 MB mapped, none live). `shared` holds three times its live data:
spans are also made as scratch, so its pages fragment as decision 7 foresaw; it is the group to look at next.

Later, after `SourceSpan` moved into a packed `Int64` and AST/typed bodies became columnar, extending the groups showed:
- `permanent` (`IrSymbol`, `SourceAnchor`, `DeclarationId`) maps 1.7 MB for 1.5 MB live at `tables-end` (1.6 MB for
  1.5 MB live at `backend-end`).
- `shared` held `CompilerType` alone and pinned 13.8 MB through `backend-end` for 0.08 MB live, so `CompilerType` was
  ungrouped (`shared` retired).
- Placing `IrValue` in `ir` (+48 MB `ir` bloat, +48 MB HWM) or `IrType` in `permanent` (+16 MB `permanent` bloat)
  fragments those groups due to transient lowering/type allocations; `IrColumnStorage` spans three disjoint lifetimes
  (`TypedBody`, `IrBody`, `HlBody`); and general 24/32/40-byte class-0 pages remain pinned by surviving runtime `String`,
  `Array`, and `(noptr)` string buffers from typing, so `IrValue`, `IrType`, `IrColumnStorage`, `IrByteColumnStorage`,
  `IrBody`, and `IrFunction` remain ungrouped.
- With `permanent`, columnar `syntax`/`typed` side tables, and `shared` retired, frozen self-compile mapped memory fell
  1065.9 → 1061.6 MB at `tables-end` (`rss` 1110.9 → 1107.1 MB), 902.4 → 900.5 MB at `ir-end` (`typed` 62.5 → 0.8 MB vs
  baseline 1.1 MB), and `backend-end` empty pages fell 157.3 → 148.1 MB.
