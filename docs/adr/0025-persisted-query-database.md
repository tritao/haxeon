# 25. A persisted query database: one store for the compile server and one-shot builds

Date: 2026-12-04

## Status

Proposed. Migration step 2 has started: the store's format, `StableKey` and the key identity, the Fingerprint policy for
`QueryKind` and the Value policy for `ComputedQueryKind`, and `QueryDatabase.save` and `load`, which drops a memo that read
what the process does not persist, are in `compiler.query` (`QueryStore`), checked on synthetic queries
(`tests/compiler/QueryStoreMain.hx`), with segments written after each build and replayed in order (`QueryStoreFiles`) and
the refusal of 5 (`QueryDatabase.readsComplete`); no kind of the compiler persists yet, and the mapping is still to come. Amended the same day: the IR is persisted as `IrBody` columns
(`docs/design/IR_CORE_COLUMNS.md`), so its codec is that plan's step 5, and the store is read through a memory mapping.

It replaces one sentence of ADR 0003 §1, "Persisting it on disk is not part of this record". ADR 0005 (compilation units) stays proposed, as a layer above this one.

## Context

Incremental builds exist only in a compile server's memory. A worker keeps one session (`SessionState`): the modules, the
typed program, the semantic workspace and the query database with the IR and backend memos. It exits after
`HAXEON_COMPILER_IDLE_SECONDS` (default 90) without a request, and everything it held is lost. `HAXEON_COMPILER_SERVER=0`
compiles from scratch every time.

What survives a process today:

- the CLI's input fingerprint, which skips a build whose inputs are unchanged, and its digest store;
- the artifact cache, which restores a whole action's outputs or nothing;
- `<output>.live.state`, the live-patching history (`hl/persistence`).

Nothing parsed, typed, lowered or encoded survives. The gap is large: on the compiler's own sources a cold compile costs about
54 G main-thread instructions, a warm body edit about 2 G and a warm no-op 0.76 G (`tests/perf/*-baseline.json`).

Four designs were weighed:

1. **Snapshot `SessionState`.** Needs a codec for every structure in the session (typed programs, the semantic workspace,
   per-module fingerprint maps), most of which have none and are about to change (M4c). Loading would decode the whole
   program before the first query, so a restart would cost close to a cold build. Rejected.
2. **Stage memos keyed by content digest.** A digest of a function costs as much as encoding it: one stage's 8,538 functions
   take 3.1 s to encode and 0.4 s to hash, while the pass takes 30 ms (`docs/design/QUERY_ENGINE.md`, "Digests"). The engine
   dropped content digests for IR for this reason. Rejected.
3. **Compilation units first (ADR 0005).** They make libraries cheap and can be shared between checkouts and CI, but they do
   not answer a restart: the compiler and most apps are one large unit, and the stdlib is about 26k lines against 267k in
   `src/`. Kept, as the layer above.
4. **Persist the query database itself**, as rustc's incremental directory does: the recorded reads and revisions on disk,
   values loaded on demand. A memo is validated by its recorded reads down to the build inputs, which are already digested by
   content (`BuildInputs`), so nothing needs a digest of IR. Chosen.

## Decision

### 1. One store, two modes

The store is the database written to disk. A compile server loads it when it starts and writes to it after each build it
takes, so an idle exit loses nothing. A one-shot build reads the same store and writes it back. There is no second
persistence path: a running server is the store already in memory.

### 2. Everything a build reuses lives in the database

A value a later build reuses, and the reads it was made from, are database entries. The engine need not compute them: a
recorded kind (`RecordedQueryKind`, the typer's units) is an entry like any other. The exit test for each migration step is
"no state a build reuses lives outside the database", not "the engine computes everything", so this does not require a
demand-driven typer.

Three kinds of state stay outside, deliberately:

- **History.** What was published cannot be derived from sources: the HashLink assembler state and function cache, the
  published slots, the Wasm patch state, and `TypeRegistry`'s descriptors of the previous build, which classify a class
  change (`ModuleChangeAnalyzer`). History is an input to the database, keyed to the published module as `.live.state` is
  today, not to the configuration.
- **Editor recovery state** (`lastGoodAst`, `recoveredAst` in `ModuleState`). It serves the language server, not builds.
- **Process interning tables.** Never persisted; see 3.

What the database does not hold today: `objects`, `lastTypedProgram`, `semanticProgram`, `programFacts`, `inlineCache` and
the per-module fingerprint maps (`SessionState`, `ModuleState`), the frontend prints and canonical forms
(`QUERY_ENGINE.md`, inventory, "Stays here"), and the backend's caches (`IrVerifyMemo`, `HlLoweredCache`, `HlWriterCache`,
`PipelineSnapshot`, Wasm module reuse; engine slices 6 and 7).

### 3. Stable keys, enforced by type

Every key written to the store, and every identity inside a written value, is a `StableKey`. The store's writer accepts
nothing else, so writing a bare process-local id is a compile error rather than a silently wrong build.

Ids handed out in first-seen order within one process are never written: fact ids (`DeclarationFacts`), `IrSymbol` ids,
`IrTypeIds`, interned names, query keys. Each file carries an identity table (for a fact, its aspect and name), and loading
remaps the file's indices to the process's ids. A table, not hashes such as rustc's `DefPathHash`: it cannot collide, which
an absolute byte-for-byte invariant needs.

A fresh process seeds its interning tables (`IrTypeIds`, `IrSymbol` and the others) from the store's identity table, in the
file's order, before it interns anything else. The file's indices are then the process's ids, and values that hold ids
(`IrBody` columns among them) are used as they are; ids the build adds come after. Only the first store a process loads can
seed it: a second one (a server that serves another configuration, or ADR 0005's units) is remapped as it loads, and a mapped
body of it is copied to the heap rather than read in place.

A `StableKey` renders as the name today ("a name always denotes the same id", `docs/design/INTEGER_IDENTITIES.md`) and as
the structured identity after M3; that change bumps the format. So M3 does not have to come first, and the type can land
kind by kind.

### 4. Each kind declares how it persists

At registration a kind declares one policy:

- **Recompute** (the default): only its reads and revisions are written; it is computed again when asked for.
- **Value**: its values are written with its codec and loaded on demand.
- **Fingerprint**: a digest of its value is written, which keeps early cutoff for its readers without storing the value.

A kind writes values only where reading one costs less than computing it, measured. Small kinds already digested by content
(facts, contributions, summaries) are fingerprinted for free. IR is not fingerprinted until its digest is cheap, and then
once per distinct function object, not once per stage: a stage returns an unchanged function as the same object.

### 5. Reads are recorded in every build whose results are kept

Since `1e04d61b5`, a compile that keeps no session records only `Unit` reads (`DeclarationReads.unitsOnly`), which saves 2.3%
of a cold build (66.99 → 65.44 G). In disk mode every build is followed by another, so every build records full reads. One
decision, "this build's results are kept", sets `unitsOnly`, and the writer refuses records made with it set: a missed link
would otherwise let the next build skip retyping units it should retype, with no visible failure. The 2.3% is then paid by
every build, which makes cheaper read recording (table entries carrying their fact ids) worth doing.

### 6. The file

- One store per configuration and compiler build. A mismatch is a cold build; there is no compatibility code.
- The store is mapped into memory read-only. Metadata is laid out as flat columns and read in place: revision columns, the
  reads pool and the identity table, about 32 bytes per function per stage kind. A build pages in only what it touches, and
  the operating system's page cache shares it between processes. Values are found through an index.
- A frozen `IrBody` is read in place from the mapping, through the accessors every pass already uses (`body.opcode(row)`,
  `body.operand(row, index)`), once every frozen body has one storage form, on the heap or mapped. A second form would put a
  test on every read, which is what shelved the 16-bit columns; packing frozen bodies into one block
  (`docs/design/COMPILER_DATA_LAYOUT.md`) serves memory, narrow columns and this store at once. Values that are object
  graphs are decoded from the mapping when asked for.
- Validation reads only revisions (`ComputedQueryKind.changeIfVerified`, `changedAt`), never values, so values can stay on
  disk until a query asks for one.
- A whole-program walk reads persisted contributions, not function bodies, so a signature edit does not load every body.
- Writes are incremental and never touch a mapped file: a build appends a new segment file, and compaction writes a new file
  and removes the old one once nothing maps it. Windows refuses to rename or delete a mapped file, and a file truncated
  under a mapping faults the reading process instead of raising an error. An edit build does not rewrite unchanged values.
- No compression at first. Reading is bound by decoding, not by the disk. Should the store's size matter (many
  configurations, units shared through CI), compress each block on its own with LZ4 (`portable.Lz4`), never the whole file, which
  would defeat loading on demand.
- Mapping needs a binding in the runtime that gives Haxe a bytes view the collector does not own.

### 7. Codecs are fast and come from one declaration

The IR is persisted as `IrBody` columns, the representation the passes already edit (`IR_CORE_COLUMNS.md`), not through
today's object codec. Writing a body is writing its Int columns; reading one is a view or a copy, with no per-instruction
decoding. That is `IR_CORE_COLUMNS.md` migration step 5 ("the codec writes bodies", `IrBodyCodec`), not a second codec;
it replaced `IrFunctionStateCodec` once the generator emitted bodies.

A body's provenance is columns too (anchor, start, end, line, column, origin), not a pool of `SourceProvenance` objects:
the pool holds about one object per row, so it is the largest part of a written body and most of the cost of reading one
(Measurements). The columns are fixed-width, each row's fields as they are rather than relative to the row before, so
a reader can take them in place; the store's compression takes out what relative fields would have.

Everything else the store writes is binary too: strings and identities as indices into the file's tables, into one reused
buffer, never a `Bytes` per string. Each persisted type's encoder, decoder and equality come from one declaration rather than
hand-kept traversals.

Budget, on the compiler's own sources: writing a full stage's bodies costs at most 5% of a cold build, and reading the final
IR costs at most a tenth of the IR stages it replaces.

### 8. Incremental equals fresh, across restarts

ADR 0003 §10 holds across processes:

- the compiler tests' warm-versus-fresh comparisons also run as build, exit, new process, edit, build;
- after a restart, a no-op build computes no query, and an edit computes as many queries as a live session would;
- `--check-reuse` runs on a loaded store, and each kind's codec round-trips in check mode;
- one warm-versus-fresh run over many varied edits is the gate for turning disk mode on. The byte-identical self-compile
  compares fresh builds only and cannot see a warm build that differs from a fresh one.

## Measurements

Taken 2026-12-04 on Linux x86-64, the compiler on the HashLink VM (JIT), pinned to one performance core, compiling its own
sources (950 files).

| | |
|---|---|
| Cold compile | 24.6 s wall; IR generation 2.0 s, IR stages (`ir-assembly`) 5.9 s, backend lowering 2.6 s |
| Final IR | 12,896 functions, 145 MB (`--ir-output`), median function 3.8 KB |
| Same IR compressed with `zstd -1` | 16.8 MB (8.6×); 84 MB of the 145 are printable runs of 6 or more bytes |
| `IrFunctionStateCodec.encode`, all functions | 5.4–9.0 s (16–27 MB/s), allocating 652 MB |
| `IrFunctionStateCodec.decode`, all functions | 1.8–2.2 s (65–79 MB/s), allocating 875 MB |
| Writing the IR dump in the compile | 4.0 s, allocating 2.35 GB |

Why the encoder is slow:

- Every instruction writes its constructor's name as a string (`IrInstructionCodec.begin(output, "ConstInt", 2)`); the
  commonest strings in the file are `ConstInt`, `FieldGet` and `FieldSet`, about 86k occurrences each.
- Every string goes through `Bytes.ofString` (`IrTypeCodec.writeString`): a malloc-backed buffer with a finalizer and a GC
  root, and a UTF-16 to UTF-8 conversion. In the profile, malloc, free, root registration and UTF-8 conversion take about a
  fifth of the encoding thread, and GC marking a third of all samples.

So the object codec cannot meet the budget in 7: writing one full stage costs about as much as all the IR stages together,
and reading the final IR costs a third of them.

The columns were measured the same day with a prototype writer and reader over the `IrBody` of every function of the final
IR (origin 5b1e42047: 14,457 functions, 934k rows; cold compile about 20 s wall, IR stages 4.1 s; same machine and pinning).
Int columns were written as 32-bit integers into one buffer, strings and the provenance pool as they are held; the opcode
columns read back identical.

| | Object codec | `IrBody` columns |
|---|---|---|
| Write every function | 5.4–9.0 s | 0.3 s (0.7 s on a cold first round), about 290 MB/s, 31 MB allocated |
| File tables (60k strings, 4.3k types, 24k symbols) | — | 0.06 s, 3.4 MB |
| Read every function into arrays | 1.8–2.2 s | 0.43–0.72 s, 193 MB allocated |
| Size | 145 MB | 86 MB; 15 MB with `zstd -1` |

Writing meets the budget in 7. Reading into arrays does not yet (0.41 s is a tenth of the IR stages), and reading in place
from a mapping costs only the index. What the file is made of:

- **Provenance, 39%.** `provenancePool` holds 925k entries for 934k rows, so reading builds as many `SourceLocation` and
  `SourceProvenance` objects. Provenance as columns (7) removes most of the size and most of the reading cost.
- **Every other column fits 16 bits** (opcodes 8) but for `auxes`, which holds a 2^31 marker. Narrow storage stays a later
  choice: size is not what limits the store.
- **Row links, 9%.** `previousRows` and `nextRows` follow from row order in a compacted frozen body, so they need not be
  written.

With those, the final IR comes to an estimated 25–30 MB uncompressed. Bodies were converted from objects for the measurement
(`IrBodyBuilder.encode`, 1.6 s, the conversion step 5 removes); the columns are the same as the pipeline's.

`IrBodyCodec` itself was measured once the object IR was gone (17,779 functions, 925k rows; cold compile 19.9 s, IR stages
4.35 s; same pinning). With its own identity tables in every body, writing took 1.6 s and reading 1.45 s (102 MB): half the
writing went to each body hashing and converting the same names again, and a fifth of the reading to interning positions
row by row. With one identity table per file and positions as a table (rows index it), writing takes 1.05 s and reading
0.95 s, for 46 MB of bodies and a 20 MB table (positions are most of it: most rows have their own). What is left is the
storage form: writing copies every column an integer at a time through a checked set (a quarter of it), and reading
rebuilds rows through a builder and interns each position into the process's table (over half of it). Bodies whose frozen
columns are bytes write as a copy and read in place, which is where the budget in 7 is met.

`TypeRegistry` was checked as a possible warm-versus-fresh hazard, since it hands out ids from a counter in first-declaration
order. Its ids reach only the live identity state (`Compiler.exportIdentityState`); the class compatibility classification
compares names, types and signatures. Plain output does not depend on them.

## Migration

1. **The codec writes bodies** (`IR_CORE_COLUMNS.md` steps 5 and 6): the generator emits bodies, the codec writes columns,
   and the object IR goes. Provenance becomes columns (7) and compacted bodies drop their row links. It stands alone, since
   `.live.state`, check mode and `IrFunctionDigest` use the codec today. Exit:
   writing and reading the self-compile's bodies, measured against the budget in 7. Packing frozen bodies into one storage
   form (`COMPILER_DATA_LAYOUT.md`) goes with it or right after, as mapped bodies need it.
2. **Store core and `StableKey`**, built and tested on synthetic kinds and inputs, as engine step 1 was: the file, the
   identity table and the seeding of 3, the mapping binding, metadata read in place, lazy values, segment files, the
   policies of 4, the refusal of 5.
3. **Kinds join as they are ported.** The frontend (engine step 3, slices 3c and 3d, M4c), then the backend (engine slices 6
   and 7, after module sections slice 4d deletes most of `hl/persistence`). Each kind gets its policy, its codec and a round
   trip in check mode when it moves, so there is no half-persisted mode.
4. **Turn it on**: the compile server's persistence first, then one-shot builds, each behind the gate of 8.
5. **Units (ADR 0005)** on top, built from the same stable keys and codecs.

Steps 1 and 2 can start now. Steps 3 and 4 are weeks of work and get their own go-ahead.

### Step 3 plan (proposed, for review)

**Order: the backend chain first.** Step 3 above puts the frontend first, but its reused state is not on the engine yet
(`semanticProgram`, `lastTypedProgram`, the prints: engine slices 3c and 3d, M4c), so nothing of it can be persisted before
that work. The chain from IR generation down can be persisted now, because IR generation already cuts off by value:
`generation.put` compares the IR a typed function makes with the kept one (`IrFunctionStateEquality.same`) and returns the
kept object when they are equal, so every stage memo after it holds by identity. After a restart typing runs cold, each
function's new IR is compared with the stored one, and the stored object comes back; the IR stages, the inliner, the verifier
and lowering then find their memos. The frontend follows once 3c, 3d and M4c have put its state in the database.

The premise was checked on the self-compile (HashLink, origin 1f116713c), by a digest of each function's encoding, which names
its identities rather than holding process ids. Two cold processes agree on all 15,441 IR generation values. A session that
built cold, then took the perf guard's signature edit and a body edit that adds a lambda and an anonymous structure (1,277
functions changed), holds IR generation values equal to a cold build of the edited sources in another process for all
15,444 functions, and the same final IR for all 15,662. So a function's IR does not depend on what the process compiled
before it, which is what lets a restarted process find the stored IR.

**What the database holds after a build** (self-compile with a kept session, origin 1bd81fa2f): IR generation 15,441
functions; the per-function stage kinds about 15,000 memos each, but a stage returns an unchanged function as the same object,
so all kinds together hold 21,367 distinct function objects: 1.39 M rows, 69 MB of bodies with one shared identity table of
18 MB (`IrBodyCodec.encodeShared`). Other values: stage facts (31,089, interned print ids), static references (14,640), the
ABI tables (15,657 and 3,628), shared calls (15,657), inliner forms and callees (15,657 each), helpers and derived bodies
(1,076 functions). Walks, contribution summaries and steps keep their state outside the kinds' values. The frontend's kinds
(`ir-objects`, `declaration-keys`, `module-names`, `program-names`, `owner-specializations`, `initializer-inputs`) hold typed
or syntax objects. Cold self-compile, for scale: about 20 s, of which the frontend about 10 s, IR generation 2.0 s, IR stages
4.35 s, lowering 2.6 s.

**Mechanisms:**

- **A function table.** Every distinct `IrFunction` a kind holds is written once: its body through `IrBodyCodec` and its
  declaration (name, kind, retention, provider, arguments, result). A kind's value, a stage memo's input (`madeFrom`) and an
  inliner form refer to functions by their place in the table. Versions are process-local and never written: loading gives a
  function its version and rewrites each memo's recorded input to it, so `madeFrom` holds for the loaded object. One decode
  per distinct object, shared by every kind that holds it.
- **Seeding (decision 3).** `IrSymbol`, `IrTypeIds`, positions and names are seeded from the store's identity table before
  anything is interned, so a loaded body's columns are used as they are.
- **Facts by fingerprint.** A stage fact's value is an interned print, an id of one process. The store writes a digest of
  each print (decision 4, Fingerprint); after a restart a fact computed again keeps its revision when its print has the
  stored digest, so its readers hold.
- **Walks, summaries and steps recompute** at first. They run once after a restart from functions that hold by identity, and a
  result equal to the stored one leaves its readers alone. A Value codec is added only where measured worth it.
- **Other values get codecs kind by kind** (inliner forms and callees, static references, ABI tables, shared calls and helpers,
  `hl-lowered` in live builds), or Recompute where computing is cheaper than reading (decision 4). The frontend's kinds stay
  Recompute until the frontend is ported.
- **Lazy values.** A value is decoded when a memo is first read (`current`, `value`); reading in place from a mapping waits for
  one storage form of frozen bodies (`COMPILER_DATA_LAYOUT.md`, step 7(c)).

**Slices**, each with its own measurement and the restart test of decision 8 growing with it:

| | Slice | Exit |
|---|---|---|
| 3.1 | Function table, version rewriting, IR generation as Value | after save, exit and load, IR generation returns the loaded object for every unchanged function |
| 3.2 | Seeding of the interning tables | loaded bodies used without remapping; ids added after the seeded ones |
| 3.3 | Per-function stage kinds, helpers and derived bodies as Value; stage facts by fingerprint; walks and summaries recomputed | a restarted no-op build runs no per-function transform (counted); `--check-reuse` on a loaded store |
| 3.4 | Inliner, verifier, ABI and HashLink kinds | a restarted no-op build lowers no function; warm-versus-fresh mains as build, exit, load, edit, build |
| 3.5 | Measure the restart on the self-compile and the UI app | the numbers below; then step 4 |

Slice 3.1 as built: the store writes object tables after its kinds and reads them before the memos (`QueryObjectTable`, format
version 2); `IrFunctionTable` numbers each function once per store and encodes a segment's functions with one identity table;
`ir-generation` persists with its keys named by symbol name and its values written as function numbers; a `Compiler` made with
a store (`StoredQueries`) loads it before its first input is set. Versions need no rewriting yet: nothing persisted records
one until the stage kinds join (3.3). `tests/compiler/IrStoreRestartMain.hx` checks a restart, an edit after one, and a store
of two segments. On the self-compile a whole store of IR generation is 55 MB, written in 1.36 s and loaded in another process
in 0.7–0.9 s, every body decoded as it loads.

The restart wiring, off by default: `--query-store=DIR` (`CompilerRequest.queryStore`) names the store's directory. A session
that makes a new compiler loads it under the identity of the compiler's build and the session's configuration; after a build is
answered the compile server writes it (`CompilerSession.saveQueryStore`), as the one-shot compiler does after its build. A session
in step with the store appends a segment when a memo was computed since the last one (a build that only verified writes
nothing); a session of another directory or configuration, or a store of 16 segments, writes it whole. A store keeps the session,
since it is written from complete reads. `tests/tooling/QueryStoreSessionMain.hx` checks appends, a restart that adds to the store
it loaded, and another configuration replacing it. A one-shot self-compile restarted from its store writes a byte-identical
module; until the stage kinds persist it saves nothing, as every function is typed and lowered again, and each restart appends
the IR generation memos it recomputed.

Slice 3.3 as built (format version 3):
- **Stage kinds.** Each stage's kind persists, keyed by function name and part. Its values are function-table numbers, and what
  a memo keeps by slot travels with its value: the codec is given the slot. That covers the input it was made from, its summary
  and its helper requests. The input is written as a version, which the function table maps to a number once every kind has
  numbered its functions, so the order kinds are written in does not matter.
- **Families.** Kinds an owner registers when first used (stage kinds, helpers) name a family, and a load asks the family's
  maker for them (`QueryDatabase.makesKinds`).
- **Facts.** Stage facts persist by space, kind and key, with their values and the interned texts, so an interned value names
  the same text after a restart.
- **`ir-objects`.** Its values hold typed declarations, so it persists by fingerprint: the object's canonical encoding,
  compared exactly (`persistByFingerprint`).
- **Unverifiable memos.** A loaded memo whose reads are not all in the process never holds, but keeps its value for early
  cutoff, so its readers hold when it is computed again the same. This covers the boot functions, which read typed fields
  compared by identity.

On the self-compile, a restarted build makes 13 functions in the stages instead of about 400,000: the entry point, as every
build does. IR assembly falls from 4.4 s to 2.7 s, and most of what is left is the inliner (1.4 s) and the walks. The output is
byte-identical, and `--check-reuse` passes on the loaded store. The whole store is 129 MB, and a restart appends 13 MB of
recomputed IR generation memos.

Slice 3.4 as built:
- **Inliner.** Its forms and callees persist (family `ir-inliner`). The function table numbers bodies as well as functions, so a
  form and the function it was made from share one body after a load. A callee's component is labelled by the member with the
  lowest name and written as that name: a label by function key, a number given in the order a process first sees names,
  changed every callee read after a restart.
- **Lowering.** `hl-lowered` persists through `HlLoweredStore`: each function's HashLink code as lowering made it, its source
  function, and its requests with their answers. A request is a number of one process, so the store writes the requests
  themselves once each and a load numbers them again; a loaded function is relocated into the build's tables as a function an
  earlier build of the session lowered is.
- **Facts compared in place.** Lowering and the verifier give a fact a number that keeps while the answer it was worked out
  from is the same, so the number means nothing to another process. Such a stage prints its answers (`IrFactPrints`): a store
  writes a fact as the interned print of its answer, and a fact loaded without an answer in the process compares the print of
  the answer it gets with the stored one. The prints are made when the store is written, not while building, so a cold build
  costs what it did.

On the self-compile a restarted no-op build lowers no function (14,815 linked as they were stored) and makes 13 functions in the
stages, release and development alike; the verifier, which development builds run, re-checks no function. Release: the inliner
falls from 1.4 s to 0.12 s, IR assembly to 1.5 s, the backend from 2.4 s to 0.45 s, and the restart from 17.8 s to 16.7 s.
Loading costs more, 3.05 s against 2.1 s, as the store grew from 170 to 246 MB with the lowered code, written four bytes an
operand. A cold development build with a store writes it about 5% slower; the build itself allocates the same. The output is
byte-identical, and `--check-reuse` passes on the loaded store.

Slice 3.5, the restart measured (release self-compile, 950 files; the UI app's development build, 339 files; one-shot, a cold
build writing the store, then a restart of the same sources loading it):

| | Self-compile, cold | restart | UI app, cold | restart |
|---|---|---|---|---|
| Build (`stamp`) | 17.4 s | 14.9 s | 4.94 s | 4.54 s |
| Loading the store (`prepare`) | 0.2 s | 2.9 s | 0.28 s | 0.92 s |
| Parsing and declarations (`frontend`) | 2.35 s | 2.34 s | 0.99 s | 1.01 s |
| Typing bodies (`typing/lowering`) | 6.6 s | 6.8 s | 1.35 s | 1.67 s |
| IR generation | 2.2 s | 2.25 s | 0.40 s | 0.66 s |
| IR stages (`ir-assembly`) | 4.46 s | 1.64 s | 1.73 s | 0.58 s |
| Backend | 2.48 s | 0.46 s | 0.30 s | 0.08 s |
| Functions made in the stages | about 400,000 | 0 | 178,007 | 0 |
| Store | 244 MB | +14 MB | 66 MB | +8 MB |

Both outputs are byte-identical to the cold build's, and a restart makes nothing in the stages, as a rebuild of the same code in
the session does not. That took two fixes. A stage fact whose value is a function is given as the function
(`IrFactSource.functionValue`), so the store writes the function, not a version of the old process: written as a number, the UI
app made 360 functions again. And what a stage without a
memo makes every build (the entry point, the pruned initializer) or a stage's `finish` adds is frozen and kept as last build's
when the same (`IrStageMemos.settle`, kinds the store keeps): only the inliner did that before, from a map of the process, so
the stages before it made both again in every build, warm too. The encode point, past which the stages never compared what they
made, is gone with it: it was the first assembly stage, so no stage ran before it.

Every leak of a process's numbers into a memo shows as functions made again after a restart, so the guard is the restart itself:
`tests/integration/test-store-restart.sh` builds the compiler's own sources cold with a store and again from it in another
process with the reuse checks, and fails on any function made again in the stages, any reused result that differs from the one
made again, or any byte that differs. The edit replay runs across restarts too (`test-edit-replay.py --restart`): each edit is
built by a compile server restarted from the store the last one wrote, and must write what a fresh build writes. Both run in
`compiler-guards`. The reuse checks are not part of a store's identity, as they change nothing a compile makes, so a store
written without them is checked as it is. They found one more difference at once: a body read back from a store had dropped the
value ids past its last named value, so an edit of it numbered the values it added otherwise; the decoder now keeps them.

What is left is the frontend and the load. Typing is not stored yet, and on the UI app IR generation is slower on a restart than
cold, as it compares each new function with the decoded one (the open question below). Loading is mostly decoding every stored
body into the process's tables (row by row, each position interned): seeding (3.2) and bodies read in place (7) are what remove
it, not a faster codec. The ABI is still computed again (0.24 s on the self-compile), as decision 4 allows.

**Expected.** A restarted self-compile skips the IR stages and lowering, about 7 of 20 s, less the load: decoding every stored
body costs about 1 s as measured, and IR generation's comparison needs every generation value. Writing a cold store is
about 87 MB, about 2 s at the measured rate; edit builds append only the objects they made (segment files). Both should run
after the build's response, while the server is idle, not on the build's own path.

**Open questions.** Whether IR generation compares a decoded value or a digest of the new IR's encoding (the digest avoids
decoding values nothing else reads); when the store is written in a one-shot build, which has no idle time; the store's size
per configuration.

## Consequences

- An idle server exit, a crash and a one-shot build all start from the last build's results instead of from sources.
- Every kind carries a persistence policy and, for Value, a codec: more to maintain, offset by deriving codecs from one
  declaration.
- Process-local ids cannot leak into the store by construction.
- Every build pays for full read recording (2.3% today) and for writing the store.
- The floor of a one-shot build stays at VM start-up, about 1 s of JIT, until lazy JIT or an ahead-of-time compiler.
