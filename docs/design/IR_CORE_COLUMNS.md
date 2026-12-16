# The IR core in columns

Status: accepted (`COMPILER_DATA_LAYOUT.md` step 7). The user chose a full migration to bodies edited in place, with a
checkpoint once the inliner stage runs on bodies, where steps 4 to 6 of the migration are decided on measurements.
Migration steps 1 to 6 are done: bodies are the only IR form, and `--check-ir-body` checks the layout of every verified
body. Depends on the ADR 0006 decision
about how flat records are declared; see "Both builds".

## Problem

A function's IR is a graph of small objects. Each instruction is an `IrInstruction` enum value wrapped in a `Located` (the
instruction and its provenance); each value an `IrValue` object (id, name, type); calls, phis and enum constructions carry
operand arrays; each block an `IrBlock` with an array of instructions. A pass that changes one instruction makes a new
one, a new array for its block and a new function, and most passes then build their own tables indexed by value id beside
it. Live, the IR costs about 133 bytes per instruction (the census at the self-compile's second collection: 103 MB of IR
records and their arrays for 777k instructions), and every analysis repeats a walk over objects to recover what a column
would give directly (a value's definition, its type, its uses).

## Proposal

1. **A function body is a table.** One `IrBody` per function holds rows of instructions in parallel `Int` columns:
   opcode, output value id, operand range in one operand pool, one auxiliary field (a constant, a type or symbol id, an
   index into a pool), a provenance id, and the links that order rows within their block. Values are typed ids
   (`IrValueId`): a value's type is a column indexed by value id, its defining row another, and its debug name a column
   only debug output reads.
2. **Types and symbols are ids.** Types are dense ids from the process-wide `IrTypeIds`, given where the generator lowers a
   type, field and function names interned `IrSymbol` ids. Comparing two types or two names is comparing two integers.
3. **Passes edit bodies in place.** A pass changes rows, operands and links of a body it owns; nothing is copied per
   edit. `IrBodyBuilder` makes new bodies: the generator's, inlined copies, and compactions. A pass that only reads keeps
   its tables in `IrPassScratch`.
4. **The codec writes columns.** `IrBodyCodec` writes and reads the columns as they are, instead of walking
   values and instructions.

## Why in place

The first prototype rewrote bodies as `IrFunctionRewrite` rewrites objects: a pass that changed anything built a new body.
Measured on the inliner's cleanup chain over the self-compile's 8,628 functions, each pass on the same input, results
compared with the object passes' (no difference):

| Pass | Objects | New body per change | Edited in place |
|---|---:|---:|---:|
| constant branches | 61 ms / 20.0 MB | 92 ms / 41.1 MB | 46 ms / 10.4 MB |
| dead pure values | 105 ms / 10.0 MB | 310 ms / 56.1 MB | 45 ms / 0.8 MB |
| jump threading | 64 ms / 9.2 MB | 124 ms / 53.0 MB | 55 ms / 10.2 MB |

Rebuilt, columns lose to objects; edited in place they win, and what the in-place versions still allocated was their
analyses' maps. Over the final program (647k rows) a read walk takes 17 ms on bodies and 54 ms on objects, and the
columns take 42.6 MB, about 0.4 of the objects.

Columns only for the backends (encode after the last pass, the passes on objects) were rejected: the encode (about
0.3 s and 68 MB, after the last collection) costs what HlLower's walks would save, and the objects stay alive for the
caches, so both forms are kept for good. Removing `IrBody` keeps the IR's size and the per-edit records.

## Both builds

The body is written once, behind `IrBody`'s inline accessors with private columns, so every pass reads
`body.opcode(row)`, `body.operand(row, index)`, `body.valueType(value)` whatever the storage. The storage is the only
thing that differs:

- **Stock Haxe:** parallel `Array<Int>` columns (`hl.types.ArrayBytes` on HashLink: flat, no per-row object).
- **Haxeon:** the same, until inline `Array<S>` exists (ADR 0006 gate 1); then a row may become a struct in one array if
  measuring shows it pays (rows read together, one bounds check), or the columns `NativeColumn`s (`ARENAS.md`).

This is the dual declaration the proposed ADR 0006 amendment describes, confined to the package that declares the storage;
passes never see `#if haxeon`.

## Migration

One conversion at a time: objects are encoded into bodies at one point of the pipeline, everything after it reads and
edits bodies, and each step moves that point upstream. A pass moved alone, with a conversion on each side, would pay an
encode and a decode per call. Each step leaves the output byte-identical, so the self-compile is the check between steps.

1. `IrBody` beside the current IR, with conversions both ways; the verifier checks a round trip on every function
   (`--check-ir-body`, off by default: it copies every function). *Done.* Then bodies become editable, with the layout and
   freeze checks, and the cleanup passes (constant branches, dead pure values, jump threading, unreachable blocks) get
   in-place versions, checked against the object passes in `IrBodyMain`.
2. and 3. **The inliner stage runs on bodies, and HlLower reads them.** The encode moves to the inliner stage's entry:
   inlining, `IrLoadStoreForwarding`, `IrScalarReplacement`, `IrStrengthReduction`, the cleanup chain, `IrGraph` and
   `IrNonNullFacts` on bodies, the stage's caches holding frozen bodies. Taken together so that HlLower's walks pay for
   the encode. *Checkpoint: allocation, peak, wall and instructions against the object pipeline decide steps 4 to 6.*
   *The inliner stage runs on bodies*: a function is encoded when it is first inlined, inlining splices and expands callees
   in place, the stage's passes edit that body, and it is decoded once at the stage's exit (back to its source when nothing
   changed it). The memo holds frozen bodies; in a compile that keeps a session the cache also holds each source's frozen
   body while the source is the same object.
   *HlLower reads the bodies*: nothing is decoded at the stage's exit. Each function of `program.functions` is its frozen body
   (`IrFunction.ofBody`; a function the stage left as it was keeps its source object and gets its source body), and its blocks
   and bindings are decoded from the body the first time something reads them, once: the verifier when verification is on, the
   reports, instrumentation, the Wasm backends, the session's comparisons of functions. A function made after the stage, or
   one without a body, is encoded once when a body reader asks for it (`IrFunction.encodedBody`). On the HashLink path the readers
   are bodies: the plain build's reachability walk and table trim, the shared runtime calls (a copy of a body with its call
   symbols replaced, `IrBodyBuilder.copyWithAuxes`), the runtime enum descriptors, natives discovery, function identities, and
   HlLower itself (edge blocks on a copy, `PhiEdges.splitBody`; non-null facts with `IrNonNullFacts.analyzeBody`; exact
   types, scalar value locals and phi moves on rows). The loop proofs of inline value-array reads (`IrLoopBounds`) still read
   objects, decoding the few functions that have such reads.
4. The program-level passes, from the last back to the first, each moving the conversion before it; `IrBuilder` emits
   rows. *Order from here* (decided 2026-12-05): positions become columns first (4a), so every later step writes and keeps
   the final form; the stages still before the encode point are then ported as redesigns (4b); steps 5 and 6 follow at
   once, so the two forms do not live side by side for long.
   - **4a. Positions as ids.** *Done.* A row's position is an `IrPosition`, interned for the process like types and symbols
     (the location's fields and the generated reason as integers), so a body holds one integer per row and no pool:
     copying a row to another body copies the integer, comparing two rows' positions compares two integers, and HlLower
     makes one debug location per position without objects. A `SourceProvenance` is made only for a reader of objects
     (decoding, until step 6), and keeps its id, so encoding it again interns nothing. Positions are relative to their
     anchors, so an edit interns new ones only where the edited declaration changed. A row view over a body may follow, if
     it reads better than the index calls without costing an allocation on either build.
   - **4b. The remaining stages are redesigned, not translated.** Those before the encode point are mostly program-level
     passes that exist because lowering runs over the whole program: the dispatch walk and dispatch rewrites, the interface
     boxes, calls and generated dispatchers, the override bridges, the checked casts, generic owner erasure. Each is split
     into what the program decides (facts: which method a dispatch reaches, which interface a value is boxed to) and a
     per-function rewrite of bodies that reads those facts through the fact reader, so in a session a function is redone
     exactly when a fact it read changed. Stages that only make sense together are merged rather than ported one by one;
     the dispatch stages are the likely case. The helpers a stage generates are bodies, derived in a session from the
     prints of what they read (`IrDerivedHelpers`), the native wrappers and tag adapters of enum tag lowering included.
   *Scalar replacement, nullable-scalar-flow and enum-tag-escapes read bodies*: the encode is at scalar replacement's entry
   (`encodedBody`), and the inliner takes each function's body as it has it. A function a stage
   changes is its frozen body (`IrFunction.ofBody`), made in place on a thawed copy or rebuilt into a body the stage owns; one
   it leaves as it was stays the same object. In a session, a function the passes before the conversion point rebuild the
   same as last time is replaced by last compile's object (`stableBodySources`), which has its body, as the inliner does with
   its own inputs.
   *Value phi scalarization reads bodies*, every run; its object version is gone. *Scalar closures reads bodies*; its object
   version is gone. *Scalar arguments reads bodies*, and splits value joins itself first (the value phi run that preceded
   it on every target that runs it). Its clones are new bodies (`IrBodyBuilder.startFrom` with new arguments), whose calls it
   redirects in place, deciding each on the body before any row changes. *Value constructors reads bodies*, expanding a
   branching constructor with the inliner's expansion (`IrBodyCallExpansion`). *The value-array rewrite reads bodies*: a function's rewrites edit a copy of its body, so the originals its place methods clone
   (still from their decoding) stay as they were; the helpers it generates are built as functions and encoded, and its
   boundary helpers are expanded with `IrBodyCallExpansion`. *The closed enum tag ABI reads bodies* (release builds), changing
   value types and constants in place. `IrEnumEscapeReach` reads a function's body when it has one and its objects before the
   encode point. *The assembly's enum tag escapes read bodies* (the target stage's walk, `escapeBodies`). *The runtime
   surface reads bodies* (`IrProgramAssembler.finish`: the runtime calls, C native calls made in place, the concrete enums).
   *Nullable scalar fields read bodies*. *Optional field storage reads bodies*, per function (`IrOptionalFieldStorage`); the value
   methods it specializes to a field path are still cloned from their decoding, as the place methods are, and derived with its
   accessors. The early prune's check reads bodies past the encode point.
   *The reflection helpers' checked casts read bodies* (`IrCheckedDynamicCasts.rewriteBodies`, each helper's casts derived from its
   version). *The checked-dynamic-casts stage reads bodies* too, and the pass has no object version left: the Wasm module
   builders encode the few helpers they run it on. *Exported functions are bodies with their retention changed*
   (`IrBody.withRetention`, sharing every column of a frozen body). *The interface stages read bodies*: value interface
   boxes rewrite rows in place (a box made before its conversion, a test or cast made a call of its helper), typed interface
   calls redirect calls and method values that carry a value object (`IrTypedDispatch.rewriteBodyValueCalls`,
   which inline enum lowering shares), and the dispatchers are generated and boxed in one stage (`typed-interface-dispatch`).
   Each dispatcher and entry is a derived helper (`IrDerivedHelpers`) that reads a print of what it is made of: the
   signature, each implementing object with the method it calls and that method's signature, and which objects those types
   name are values. *The entry prune reads bodies*: its walk reads each function's summary from its body, and its
   declaration stubs are made from the signature; encoding the functions it then drops costs the small project 0.2% more
   allocation, until the generator writes bodies (step 5). *Override bridges read bodies*: a virtual call made with other
   types than its slot's calls its adapter in place. *Struct Dynamic equality reads bodies*: a `__dynamic_equal` call
   calls the struct dispatcher in place. *Enum Dynamic dispatch reads bodies*: boxes, views, equality calls and unboxing
   casts become helper calls in place, and an enum type test is a new row that drops the type operand. A helper the
   session memo keeps is frozen when kept (`IrStageMemos.keepHelper`): the next build gets the same object, and a stage
   past the encode point would otherwise edit its body in place. *Constant branches read bodies*: a folded branch becomes
   a jump row and the unreachable blocks go through `IrUnreachableBlocks.removeBody`, whose object version is gone. With
   this the encode point is the first assembly stage: the dispatch walk and the generic owner erasure already read
   bodies, so every stage after the generator does.
   The reflection helpers (`object-reflection`) are built as functions and encoded where they are made; in a session each is
   derived (`IrDerivedHelpers`), last build's while the prints of the native and layouts it reads are unchanged. *The static
   null checks read bodies*, per function (`IrStaticNullChecks`), as does each function's summary for the walk of what
   initialization calls (`IrInitCalls`); a check is linked in place before a dereference of a static, on a copy of a frozen body. *Optional scalar flow* finds the functions with an optional value on
   their bodies; it still rewrites those few from their decoding into new functions, encoded at the end of the stage with
   the optional value helpers, which it now adds itself (the `optional-value-helpers` stage is merged into it). In a session
   the scalar forms, receiver checks and helpers are derived (`IrFunctionStages.derived`).
   *Inline enum lowering reads bodies*: its eligibility scans rows, a function that mentions a selected enum is lowered in
   place (value types, result and descriptors mapped last, loads and stores of packets linked where the instruction was, enum
   operations made calls of their helpers, and the typed interface calls such a function now carries redirected, as the
   typed-interface stage does), and the helpers, typed dispatchers and escape adapters it adds are built as functions and
   encoded. In a session, a function it changed or made the same as last build is last build's (`IrPipeline.stableChanged`).
   *Enum tag lowering reads bodies*: a function whose types or calls change is its body edited in place (value types and the
   result mapped, tag equalities, wrapped natives and Dynamic unboxes redirected with `setOperation`, index comparisons made tag
   comparisons), and its escapes and inline-enum requests are rewritten by the walk the assembly's tag escapes use
   (`IrBodyTagEscapes`, through `IrTagEscapeReader`); the native wrappers are built as functions, and the walk summaries read
   bodies (`IrWalkSummary`). *The enum specializations read bodies*: what each function names is read from its body
   (`IrEnumRuntimeSpecializations`), and the stage changes no function.
   The encode point is now a stage of its own (`encode-bodies` in `IrPipeline.assembly`),
   which runs on every target whichever stages after it run, and moves up the list as stages are ported.
   A pass that changes how a type is represented edits the value types and the result in place (`setValueType`,
   `setResult`).
5. The generator and `IrBuilder` emit bodies, with types given ids where they are lowered: no conversion is left.
   Done right after 4b.
   *`IrBuilder` writes rows*: the helpers passes build are written into an `IrBodyBuilder` as they are emitted, block by
   block (`IrBlockId` is its block handle), phi inputs added after the phi are written at `finish`, and `finish` lays the
   rows out in block order, so the body equals the encoding of the objects it replaces. A builder may be finished more than
   once; each finish is a function of its own. Declaring one value id with two types is an internal error at the row that
   does it: a body has one type per value, and would otherwise keep the first silently.
   *The generator writes rows* the same way (`IrBuilder` with locals, into `IrBuilderScratch.rows`): finishing a function makes a
   body of them and edits it in place, the iterator replacement linking its rows where the iterator calls were and the SSA
   unlinking the rows of unreachable blocks, rewriting operands through its replacements and linking the phis at their
   blocks' heads; the body is then compacted with only the values its rows and bindings name
   (`IrBodyBuilder.compactReferenced`), which is what encoding the objects declared. No builder makes a function as objects any
   more; the passes that rewrite a decoding (step 6) and Wasm still do.
   *The codec writes bodies* (`IrBodyCodec`), and the object codecs are gone. It is also how the persisted query database
   stores the IR (ADR 0025, 7): a header, a table of sections (offset and length each) and the sections, each a column of
   fixed-width little-endian integers on an 8-byte boundary, so a reader can take a column where it lies: rows in block
   order (an edit's unlinked rows are not written, so equal bodies write equal bytes), their opcodes, outputs, operands and
   auxiliary fields, the pools the auxiliary fields index, a position index per row, and debug bindings. No process id is
   written: types, symbols, anchors, texts and positions (nine integers each) are indices into identity tables
   (`IrIdentityWriter`), which reading maps to this process's ids, each entry once and when first named. A body that
   stands alone holds its tables; the bodies of a store file share one, written beside them (`writeShared`).
   Which auxiliary fields name what is declared once, per opcode (`IrOpcode.aux`), for copying, writing and reading
   alike. A code fingerprint is the same layout without names, positions, bindings or lambda ordinals, hashed and never
   read back. Reading builds a new body for now; reading in place waits for bodies that can be backed by bytes
   (`COMPILER_DATA_LAYOUT.md`), with no change to the format.
6. The Wasm lowerings read bodies (until then they decode, off the self-compile's path); `IrInstruction`, `Located`
   instructions, `IrValue`, `IrBlock` and `IrFunctionRewrite` go. Done right after 5: the object form is kept for no
   single backend, and the object escape rewrite (`IrEnumTagLowering.escapes`, which Wasm's module builders still call)
   goes with it. Besides the Wasm lowerings, the value-array rewrites (`IrValueArrayElementRewrite`,
   `IrValueArrayOptionalRewrite`, `IrValueArrayPlaceRewrite`) and optional scalar flow still rewrite a decoding into new
   functions, and passes that build helpers as objects (`.blocks`) move to `IrBuilder`'s rows first. *Done:* every
   producer writes rows, the verifier, interpreter and opportunity census read them, and functions compare on their rows
   (`IrFunctionStateEquality`); the object graph (`IrGraph`) and the object round trip went with the object IR.

   *6a. A text form of the IR, for tests* (`IrText`). Without the object IR a pass's test has nothing to write its input in
   or compare its result with: the object twin a body pass was checked against (`IrFunctionStateEquality`) goes with it.
   The text form is a format of its own, with a printer and a parser, and printing what was parsed gives the same text (a
   test of every format change). It covers what a pass reads: functions' bodies and the declarations passes consult, objects
   first; other declarations (enums, globals, natives) are added when a test needs them. Kinds, inline hints, retention,
   positions and debug bindings are not written: a test that cares asks the API.
   - Types have their own syntax, not the enum's runtime printing: `I32`, `Dyn`, `Nullable<T>`, `Array<T>`, `Iterator<T>`,
     `Obj(Name)`, `Enum(Name)`, `EnumTag(Name)`, `Abstract(Name)`, `Virtual(Name)`, `(T, U) -> R`. A name that is not
     letters, digits, `_`, `.` and `$` is quoted, as JSON strings are; so are value names and symbols.
   - A function is `function name(%0 a: T, ...): R {`, its blocks `bN:`, a row `%id name: T = Opcode %a, %b aux`, `}`. The
     auxiliary field is written as its opcode declares it (`IrOpcode.aux`), so the printer and parser have no per-opcode
     table: `#n` for a plain integer (left out when 0), a float, a quoted string, `<T>` for a type, `@symbol` (with
     `terminal` for a method call's flag), `[n, ...]` for a run, `@symbol [n, ...]` for a symbol run. Values keep their ids;
     a pass's result is renumbered first (`IrBodyBuilder.renumbered`), so it prints the same however the pass numbered
     what it added.
   - An object is `object Name value : Base, Interface { field: T; field: T native(size, alignment, offset, signed); ... }`
     (`value`, the base, the interfaces and a field's layout only when present).
   - Pass tests are files (`tests/ir/<pass>/*.ir`), run by one main (`IrTextFileMain`): `test <pass> [option ...]`, the
     declarations, the input functions, then `expect` and the functions the pass must give. `IR_TEXT_BLESS=1` writes what
     the pass gave as the expectation, for a change meant to alter it; the diff is then reviewed like code. Mains that
     check behaviour end to end stay as they are; one that builds functions as objects moves to text or `IrBuilder`.

7. **Columns in blocks** (ADR 0025, 6 and 7). The codec's remaining costs are conversions between two forms of the same
   data: writing copies every column an integer at a time, and reading rebuilds rows through a builder. A column whose
   data is a block of memory writes as a copy and reads as one. Decided:
   - *One read form.* A column is a span over its block (`IrColumn`: a `runtime.memory.Span<Int>` on Haxeon, an
     abstract over `Array<Int>` on stock Haxe, so `IrBody` has no `#if`). A read is one IR row, `SpanGet`, which the
     JIT makes the same machine code as an array read: a bound check against the span's length and an inline load
     (ADR 0029). An editable column grows by taking a larger block; there is no growable type on the read path.
   - *The collector owns the blocks* (`alloc_bytes`: no finalizer, no free). It finds a block only from its start, never
     from a pointer into it, so a span holds its block's start as its `owner` (ADR 0029), and a column packed into a
     body's block keeps the whole block alive.
   - *Text stays beside the block.* String constants, value names and binding names and identities stay per-body pools of
     strings; the block holds the integer columns. Making names `IrSymbol` ids would hash every value the generator makes,
     in every build, to save hashing only when a store is written.
   - *Row links are kept*, in memory and in the store: a body without them would need a test per read.
   - *Ids are translated on load.* The columns that hold this process's ids (auxiliary fields by opcode, positions,
     value types, binding anchors) are mapped through the file's identity table when a body is read: one
     allocation, one copy and one pass over those columns. Seeding the process's tables from the store (ADR 0025, 3),
     which makes the translation the identity and lets a mapping be read as it lies, waits until a measurement asks
     for it.

   - *The retained form is the stored form.* Freezing a body that outlives the compile (`freeze(retained)`, what a
     session keeps and a store writes) compacts it, as it does now: rows in block order, rows edits unlinked dropped,
     operands as ends, so its integer columns are the codec's sections as they lie; a body the compile drops is frozen
     as it is, unpacked. A body whose edits only overwrote entries or added values is in that form already, which a scan
     of its rows tells, and is frozen in place; a compaction shares its source's value and binding names, which it keeps. A retained body packs those
     columns into one block, in section order, each on an 8-byte boundary, and each column is a span into it whose
     owner is the block's start. The auxiliary column stays a block of its own, as bodies that differ only in it share
     the rest (`withAux`).
   - *Write is a copy, read is a copy and a pass.* Writing a frozen body copies its block's sections behind the header
     and the section table; the sections that hold this process's ids (value types, anchors, positions, the auxiliary
     fields by opcode) are written through the identity tables as now. Reading allocates the block, copies the sections
     into it and translates the id sections in place: no builder, no row rebuilt.
   - *Text stays out of the block* (above), and an edit thaws a frozen body into editable columns, one block each, as
     it does now.
   - *A body is packed where it is written.* A body is copied out of the builder's scratch columns when it is made
     (`IrBodyBuilder.finish`, compaction) and when it is read: a body made to be frozen is copied into its block there.
     Packing by copy at the freeze was measured and rejected: it saves the columns' slack, but the columns it copies
     from become short free runs among long-lived blocks, and the allocator's slow path then takes longer to find room,
     so every later build pays. Packing every body as it is made was rejected too: an edited body grows columns out of
     its block, which its other columns keep alive.
   - *Packing alone saves no memory on HashLink.* Packed where it is written (the retained compaction and the codec's
     read), with no other change, it raised the compile server's live data by 0.85% and left the no-op build's
     instructions as they were. A column copied at its exact length has no slack to save, and the allocator keeps no
     header per block, so a column of its own costs its rounding only: 8 bytes up to 2 KB, 64 up to 16 KB. Past 16 KB
     the allocator rounds to 8 KB, which a packed body of that size pays, and a packed column still holds its owner. So
     packing waits for the codec's write and read as copies, which it is for, and then packs in blocks of at most 16 KB.
   - *One block per body, superseding the spans* (later). The spans' objects came to dominate: every body held up to
     eight of them (seven integer columns and the opcodes) and up to four blocks, so the self-compile's ~16,000 bodies
     kept ~104,000 `IrColumnStorage` and ~16,000 `IrByteColumnStorage` objects live through `tables-end` and `ir-end`.
     Now every body, frozen or editable, holds all its columns in one block of its own: the integer columns in a fixed
     order from word 0, then the opcodes, a byte each. The body is itself the span over its block (on Haxeon it extends
     `Span<Int>`), and where each column starts and how long it is are plain fields of the body, not words of the block:
     a read is then one span read at the column's start plus the index, checked against the block, as fast as a
     column's own span was. A header in the block cost two more loads per read, and a read that checked its column's
     length as well as the block paid a compare per read on top of the span's, both too many instructions on the hot
     paths. So a read past its column reads a neighbour's entry, never memory outside the block, while a write checks its
     column's length, so an edit never changes another column. An edit that needs room moves every column to a larger block.
     Each worker can reuse the blocks that bodies give up when growing or packing, up to four per size class
     (under 256 KiB per worker). Only exclusively owned blocks enter this pool. Drafts use their builder's storage
     separately. The frontend drops the main thread's spares when the IR passes finish.
     Freezing still packs the columns at their exact sizes. A thaw shares the frozen body's block until
     its first edit and then copies it, at its exact size or, when that
     edit appends, with the room a growth gives, and shares its pools until it writes one; `withAuxes` copies the whole
     block rather than sharing all but the auxiliary column. A body without columns has no block. A draft
     (`IrBodyBuilder.draft`) lies in its builder's own block, which every draft reuses, with room for each column to
     double. The builder and the codec keep their own `IrColumn`s, which are scratch. Growth costs more allocation than
     a column's own did: a pass that adds one value to a packed body moves the whole block once rather than one column.
     Laying out bodies with room up front instead was tried and rejected, as IR generation's bodies are live until
     `tables-end`.

   Order: (a) `IrColumn`, one block per column, gated on the self-compile's instructions and
   the small-project VM measurement, since the accessors inline at a few thousand sites; (b) and (c) together: a frozen
   body compacted and packed into one block, which the codec writes and reads as above, measured against the write and
   read budgets (1.0 s and 0.43 s for the self-compile's bodies) and against the spans' owners, which cost 8 bytes a
   column until bodies are packed; (d) a mapping, only if (c) misses the read budget. (a) is done, on `Span` (ADR 0029).

Value types are not a way to keep the object form: an instruction's operands vary in number, so a struct per
instruction still needs an operand pool, and types and symbols must be ids to be stored or compared, at which point a
row of structs is these columns laid out by row, and on stock Haxe structs fall back to objects. Columns are kept
because passes scan one or two columns across all rows and whole columns write and map as they are; value types serve
the API over them (a row view, a position, a fact).

## Session caching model

What a compile that keeps a session holds between builds, from the encode point to the backends, as the migration stands
(the encode point is the assembly's `encode-bodies` stage, on every target). Every body a cache holds is
frozen, where the cache takes its function (`IrFunction.freezeBody`), the function a cache keeps as the source of an entry
included; a body no cache holds is the stages' own (`ofOwnedBody`), in a session as in a one-shot compile. Freezing a body that
edits left garbage in replaces the function's body with a compacted copy (`IrFunction.freezeBody` sets `fn.body`): the function
keeps its identity, but a holder of the old body object has a body the function no longer is, so code that takes a function's
body to edit it reads `fn.body` again after a cache froze it. The inline cache freezes what it keeps where it takes it
(`IrInlineCache.stable` and each cache's insertion), and `--check-reuse` checks that everything it keeps is frozen at the end of
the inliner stage (`IrInlineCache.unfrozen`). Every body reads its types from the one process-wide table (`IrTypeIds`). Keys are
function names; reuse is by object identity of the `IrFunction` an entry was made from.

- **What every build makes again** (`IrStageMemos.settle`, the kinds `ir-settled` and `ir-added`): what a stage without a
  memo of its own makes (the entry point, the pruned initializer) and what a per-function stage's `finish` adds is frozen and
  replaced by last build's function of its name when equal (`IrFunctionStateEquality.same`), so the stages after see the same
  object and reuse by identity; a store keeps these kinds, so a restart does too.
- **Stages past the encode point with a memo** (`IrStageMemos`, docs/design/WARM_REBUILD_REUSE.md): the per-function stages
  (`IrFunctionStages.run`, the static null checks among them) and the helpers they derive from a name or from declarations
  (`IrFunctionStages.derived`, the reflection helpers among them) keep what they made, frozen, by input version and facts.
  A compile without a session records the same reads in a table of its own (`IrFacts.unshared`), so it runs the code path a
  session does. The facts are one kind of table (`IrFacts`) for the stages, HashLink lowering (`HlLoweringView`) and the
  verifier (`IrVerifyMemo`): a number a stage computes, or an answer (an object, a signature, a type) compared per kind
  (`IrAnswerSource`). As a build starts, the session's table drops the facts the last build read none of, and the texts only
  they interned; a contribution memo is registered by the stage that keeps it (`IrStageMemos.contribution`).
- **Stages between the assembly and the inliner without a memo**: no cache of their own, but for the array factory's lowering in the
  value-array rewrite (`IrInlineCache.arrayFactories`, name → {source function, lowered function}): it edits every function
  that allocates an array, and reads only the function, so a function given as the same object is last build's result. A
  function a stage changes is its edited body, owned by the next stage (a copy when the stage was given a frozen one); one it
  leaves is the same object.
- **Inliner** (`IrInlineCache`): `sources` (name → the function it was given, deduplicated as above); `originals` (name →
  {source function, its frozen body}); `memo` (name → {source function, fingerprint, the functions and object prints it
  consulted, the inlined form as a frozen compacted body when a caller may splice it, the cleaned function}); `published`
  (name → the function the backends got), which a re-inlined function is compared with as rows
  (`IrFunctionStateEquality.same`); `instrumented`.
  A memo entry is reused while its source is the same object, its dependencies are the same objects and its object prints
  match, and its cleaned function with it; an unchanged inlined form is the original body itself, and an unchanged cleanup
  shares the memo's body. The inlined form of a function no caller may splice (one that does not look inlinable, or whose
  form does not fit) is not kept: its cleanup edits the body the inlining did, in place, so a session keeps one body for it.
- **After the inliner**: the published functions are their frozen bodies (`IrFunction.ofBody`), decoded only when read.

The objects stay alive in a session for as long as stages before the encode point read them, through their own caches and
`bodySources`; once the encode point is at the start of the IR stages, a session can keep the bodies alone.

Until then a session pays for both forms: the generator's objects for every function the stages before the encode point
read, and the bodies after it. The incremental perf-guard baselines (cold build, signature edit and the server's live data)
were moved up for it when the IR chain landed. Per-function reuse in the stages before the encode point (a memo per stage
and function, so an unchanged function is never read again) is what lets the session drop the objects and brings those
baselines back down.

## Checks

Allocated bytes, main-thread instructions and peak memory on the frozen input at each step, as for the other steps; the
full test driver and Wasm parity when a pass moves; the ci debug-metadata and hot-reload suites when HlLower or the inliner
moves; the self-hosting fixed point at the end. The verifier checks a body's layout (below) and that no frozen body
changed; an edit to a frozen body is an internal error at the edit.

## Decisions

Inventory: 60 instruction kinds and 7 terminator kinds. Payloads besides values are names (fields, methods, types,
globals, C natives, call targets), `IrType`s (`TypeValue`, intrinsics), `Int`, `Float`, `String` and `Bool` constants,
block ids (phi inputs, try blocks, branch targets) and two int arrays (`StaticDataAddress` bytes, `Switch` targets).

- **Rows.** Columns `opcode`, `output` (value id or none), an operand range,
  `aux`, `provenance`, and `previous` and `next` (the row's neighbours in its block, -1 at the ends). No result type
  column is needed because every result is a value and its type is a value column. The in-memory range packs a
  23-bit start and an 8-bit count into a nonnegative word. A negative word indexes a pair of full-width integers
  in the body’s overflow pool. The store still writes cumulative operand ends.
- **Rows never move.** An edit that removes a row unlinks it (its output loses its defining row); one that inserts rows
  appends them to the columns and links them where they go, so a block's rows are a linked list in the columns, in order
  when the body was just built or compacted. Every walk follows the links (`firstRow`, `nextRow`), never a range of row
  numbers. This is Cranelift's layout; it was preferred to tombstones in row ranges with blocks as chains of segments,
  which make every walk skip tombstones and step across segments.
- **Operands** change in place when their count stays or shrinks; a row that needs more (a phi gaining inputs) moves its
  run, and its int-pool run, to the end of the pools. Runs left behind are garbage until compaction.
- **Opcodes.** One per instruction kind, one per terminator kind, terminators last, so a row is a terminator when its opcode is at least `Unreachable`.
- **Terminators are rows**: the last row of a block, when its opcode is a terminator. Successor walks go through
  `successorCount` and `successor`, which read `aux`.
- **The auxiliary column** holds what fits in an `Int`: a constant (`ConstInt`, `ConstBool`, sizes, a `Jump` target), a
  type id, a symbol id (`MethodCall` packs its terminal-receiver flag in the low bit), an index into the body's float or
  string pool, or the start of a run in the body's int pool for wider payloads: phi predecessor blocks (one per operand),
  static data bytes, try blocks, `MakeEnum` and `EnumField` pairs, branch and switch targets. `IrBody` lists the meaning
  per opcode.
- **Names are `IrSymbol` ids**, process-wide interned. String literals are not names and stay in a per-body pool.
- **Types are ids** from the process-wide `IrTypeIds`, like `IrSymbol`. Until the generator emits
  bodies, the encoder gives the ids; then the generator gives them where it lowers a type, and HlLower maps a type id to
  its HashLink type through a table instead of a structural lookup per register.
- **Floats** in a per-body `Float` pool, which keeps their bits (`-0.0`, NaN payloads).
- **Blocks** have ids independent of position, a first and a last row, and an order (the layout), edited by splicing:
  removing a block unlinks it from the order and its rows from the body.
- **Values** are `IrValueId`s, an abstract over `Int`, dense and never reused: a value a pass adds takes `valueLimit()`.
  No output depends on the ids themselves: HlLower allocates registers in row order, and the Wasm backends take each body
  renumbered in the order its values first appear (the `canonical-values` stage, `IrBodyBuilder.renumbered`), since their
  lowerings order locals, root slots and the values they add by id.
  Columns by value id: type id (-1 for an id no value has), name, and defining row (-1 for arguments). The arguments are
  a column of value ids; the header (name, kind, result type id, inline hint, retention) stays as fields.
- **Replacing all uses** of a value goes through an alias column: `alias(v) = w`, and reads of operands resolve through
  it until the pass that made aliases sweeps them into the operand pool and the debug bindings (one linear walk of
  ints). This is the inliner's and the scalar passes' value substitution.
- **Ownership.** A body reachable from a cache (the inliner's memo and its cleaned and published forms, HlLower's cache,
  the codec) is frozen; editing a frozen body is an internal error, and a pass that would change one changes a copy
  (`thaw`). The copy-on-write sharing of `IrFunctionRewrite` moves from blocks to functions: a thaw of a body no edit
  touched shares its columns until its first edit, so a pass that ends up changing nothing copies nothing. A body no cache
  holds is not frozen: each stage hands the next its bodies unfrozen (`IrFunction.ofOwnedBody`), in a session too, and the
  next edits them in place (`forEditing`); a cache freezes what it takes (`IrFunction.freezeBody`). In a compile that keeps no
  session the stage lists let go of the objects of every function that has a body after each stage (`IrStageHooks.release`). The inliner edits its sources in place unless one has a value copy (copy elision reads callees' source bodies),
  and cleans each function up once every function is inlined, so callers inline the form before cleanup without a copy.
- **Compaction** rebuilds a body without unlinked rows or garbage runs, its rows in block order. It runs when a body is
  frozen and when the garbage passes half of its rows, never per edit.
- **Provenance** is a column of interned positions (`IrPosition`, migration step 4a); inlined rows keep their callee's.
- **Debug bindings** are columns of their own (identity, name, path, scope start and end, value id); only debug output
  reads them. A binding whose value a pass dropped keeps its id, which no new value may take, so one id never names two
  values.
- **What an edit costs.** Unlinking a row, changing an operand, a target or a constant, dropping phi inputs: constant or
  linear in the row's operands, no allocation. Inserting rows or inputs: appends to the columns. Splitting a block:
  relinking at the split plus a new block in the order. Against objects: a new enum value and `Located` per changed row,
  a new array per changed block, a new function.
- **Restructuring passes.** The inliner splices a straight-line callee by appending its rows, values renumbered through an
  int table, and linking them in place of the call row, whose output becomes an alias of the callee's result; a callee
  with blocks splits the caller's block after the call (the tail's rows relinked into a new block), appends the callee's
  blocks with ids renumbered, turns returns into jumps to the tail and the result into a phi at the tail's start.
  Load-store forwarding and scalar replacement unlink loads and dead stores and alias their outputs; new phis where values
  meet come from `IrSsaVariables`, which links them at a block's start.
- **Layout check.** The verifier checks each body it verifies: every linked row belongs to one block and is reached once,
  `previous` mirrors `next`, a terminator only last, operand and int-pool runs inside their pools, a defining row for
  every linked output and none for an unlinked one, no aliases left after a pass.
