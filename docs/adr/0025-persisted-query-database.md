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

The store is the database written to disk. A compile server loads it when it starts and writes to it once requests pause
after a build, and before it exits, so an idle exit loses nothing and a burst of edits writes once. A one-shot build reads
the same store and writes it back. There is no second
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

As landed in L4, a kind's `QueryKeyIdentity` writes and reads its keys itself, as what they denote, and `StableKey` is
gone: only the identity touches a key, so a kind cannot write a key's id by mistake. Most write a name. A store's reader
asks a name's meaning once per segment (`QueryNames`, `QueryStoreReader.named`), however many keys of however many kinds
name it, and makes a name a string only when it is first read. The IR stage kinds write a key as its part and its
function's name, two names, so a function is resolved once per segment, not once per part.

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

### 9. Whole-program steps read stored contributions, through one model

*Amendment, proposed after L4: the restart profile in "L4 so far" puts most of a restart outside the load.*

A whole-program step (retention, reachability, dispatch and enum uses, runtime needs, initialization order, declaration
prints, purity, the IR program's assembly) reads one contribution per unit and merges them. Six mechanisms do this today,
and none survives a restart:

- `QuerySummary`: key sets in the database, not persisted;
- `IrContributionMemo`: per function version, in memory;
- `IrWalkMemo`: the walk's edges (`IrEdges`), per function version, in memory;
- `ModuleFunctionEdges`: retention entries and helper edges, per module, in memory;
- `DeclarationPrints`' canonical contributions;
- `ProgramPurity`'s dependency edges.

So a restart makes every contribution again, decoding every stored body to do so (`typeMentions`, `IrEdges.of`). The
rule:

- **A contribution is the value of a persisted computed kind, keyed by its unit** (a function by its key, a module, a
  declaration), with a codec (decision 4, Value). It is made from its unit alone and holds while the unit's input holds.
  It is never keyed by a process number such as `IrFunction.version`: a version names one object of one process, so it
  cannot be stored. A function's contribution is keyed by the function and verified by its input, as the stage memos are.
- **A merge is a summary kind declared with the step**: a key set (`QuerySummary`, persisted: each contributor's keys, by
  identity, with the counts made again at load), or a walk (a computed memo reading the contributions it reached, as
  `QUERY_ENGINE.md` describes). There is no merge written by hand outside these two.
- **A merge does not depend on the order contributions arrive in.** What it gives is ordered by meaning (a key's identity),
  never by a contributor's or a key's number, which depends on build history once ids are seeded.
- **Removing a unit retracts its contributions**: a summary retracts a contributor not given in a run, and a sweep drops a
  contribution with its unit, so no stale contribution outlives what made it.
- **Live and restarted builds take the same path.** A server keeps contributions in its database as a restart loads them;
  there is no in-memory shortcut beside the store, which would hide what the store misses.

Gates: a restarted no-op decodes no stored body and parses no module. `test-store-restart.sh` reports both counts today (954
modules, all 43,573 bodies on the self-compile) and requires 0 of each as the slices below land. A whole-program walker
that reads bodies again then fails the test rather than showing up as a slower restart.

**Store-owned identity, later.** Once contributions are stored, what is left of the load is translation: about 0.4 s of
name resolution and 0.17 s of position interning, and 0.45 s of a 1.3 s save. Two parts:

- *Local tables*: positions and value and binding names belong to one body or module, so they are stored per module with
  body-relative numbers, needing no shared identity. This joins the numbered per-function bindings of
  `INTEGER_IDENTITIES.md`, which the typer takes on for its own allocation: one numbering from typing to the store.
- *Seeded tables* for symbols and types: L2's seeding, reconsidered now that translation, not the lazy table reads, is
  measured as the cost. Seeded ids are append-only, so they grow in a long-lived server. Compaction renumbers, so it is a
  whole-store rewrite at a request boundary with a generation number in the head, and a mapping belongs to one generation.
  Builtin ids take a fixed, versioned range, not a matched prefix. One codec takes an identity mapping, with no translation
  as its fast case, since a remapped process and the stock-built compiler still translate. Outputs stay ordered by meaning,
  and `--shift-store-ids` stays in the gate.

Per-block integrity checks replace the whole-file checksum with the same format change.

*Slice 1 (format v27)*: `IrStageFacts` uses a section-local space table with structured `(spaceIndex, kind, key)` keys instead
of concatenating synthetic `space\nkind\nkey` strings into the segment name table; `IrFunctionTable.load` reads the shared IR
identity table in place (`bytesInPlace`) with lazy per-table caches in `IrIdentityReader` (allocating nothing for unread tables
such as positions/symbols/anchors on a 0-decoded-body restart) and a dense `loadedVersions` array in place of a hash map.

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
18 MB (`IrBodyCodec.writeShared`). Other values: stage facts (31,089, interned print ids), static references (14,640), the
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
- **Walks and summaries recompute** after a restart, from stored contributions rather than bodies (a walk follows each
  function's stored summary), and a result equal to the stored one leaves its readers alone.
- **A step that reads whole bodies is kept with the store** (amended in C1): the nullable scalar flow's and the scalar ABI's
  choices read each candidate's body, so recomputing them decodes those bodies. Such a step is declared with codecs for its
  summaries and its result (`IrStepKey`, registered with the session like a contribution) and writes its memo whole: a
  digest of the program tables it read, what it was given, its functions by version through the function table, their
  summaries, its reads and its result. A restarted process takes the memo while the program's tables have that digest and
  the step is given those same loaded functions; any other function is compared as in a live build. `--check-reuse` chooses
  again and compares, as for a live memo. Other walks get this form only where a measured restart cost asks for it.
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
  maker for them. Since format 9 there are no families: the pipeline declares every IR kind (`IrPipeline.memoDeclarations`),
  the session registers them all when it starts, before any load, and a load skips a kind this process does not have.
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

### Step 4 plan (proposed, for review): the frontend, the load, and the store on by default

Step 3 is done: a restart makes nothing in the IR stages, inliner, lowering or verifier, and the output is byte-identical.
`test-store-restart.sh` and `test-edit-replay.py --restart` guard this. What a self-compile restart (14.9 s; 17.4 s cold)
still spends:

- loading: 2.9 s, decoding every stored body;
- the frontend: 2.4 s (graph 1.44, semantic 0.96);
- typing and IR generation: 6.8 s (class bodies 3.7, IR generation 2.28);
- the whole-program steps: about 2.7 s (assembly 1.7, ABI 0.24, backend 0.45, patch 0.53).

Decision 8's gate is met for `--check-reuse` and the replay. It is not met for the frontend, which is not stored, or for the
warm-versus-fresh mains, which are not run across restarts. Three parts follow. They were designed twice independently
(once in this session, once by a second model reading the code) and the two designs agree.

#### Part A: the frontend persists results, never trees

**A loaded unit is a released unit.** A kept session already releases the typed bodies of package code
(`FrontendCompilation.releaseTypedBodies`). It keeps the unit's read record, its IR, and what typing gave the rest of the
build. That state works live, under `--check-reuse`. A restart loads exactly that state for every unit. Never stored: the
AST, the typed AST, `SemanticProgram`, `TypedProgram`, the editor's copies (`lastGood*`, `recovered*`), and process
counters. Syntax is parsed again from source. A typed tree would need a codec over every typed expression and the type
graph, for a form nothing reads once the IR exists; decoding a tree costs about what parsing does.

**What a restart gets.** The no-op is answered by a stored root result (`build-result`: the artifact's digest, its
diagnostics, and reads on every input). A body edit takes the existing declaration-edit path
(`SemanticProgram.analyze`, no `cachedMetadata`) with a body edit's selection. It types only the units whose records do not
hold, and generates IR only for those. A kept unit's IR is the stored `ir-generation` value, verified through its unit's
read, not generated again and compared. This settles step 3's open question (decode or digest): an unchanged unit takes
neither.

**Facts carry digests.** `DeclarationPrints.update` moves a fact by comparing the previous canonical form with the new one.
After a restart there is no previous form. Each fact therefore gets a digest of the canonical form it stands for. The
digest is made by the same walk that compares, as a second sink (`CanonicalWalk`), so "equal by comparison" and "equal by
digest" cannot drift apart. A `Body` digest includes the module's scope key. The digests are made when the store is
written, not on the build path, as `IrFactPrints` are. A module whose source digest, scope key and extension key are all
unchanged keeps its facts without being digested. The fingerprint maps of `ModuleState` say the same thing by other means.
Their readers were `ModuleChangeAnalyzer` (58 sites) and `SessionState`; they are re-based onto the facts and deleted
(below), so there is one mechanism.

**`ModuleUnits`**: one record per module (kind `module-units`, an `ofState` Value). It replaces `typedFunctions`,
`typedSourceRevisions`, `typedBodies`, `typedReaches`, `inferredSignatures`, `declarationTypeDigests`, `keyPathUses`,
`structures`, `madeObjects`, `typingWarnings`, `irFunctions` and `pendingIrFunctions`. Each unit
holds:

- a header: name, origin, flags, signature;
- `Null<TypedFunction>` in memory only (null is the released form, now a type rather than an emptied statement list);
- its reaches, products and warnings;
- its IR, through the function table.

`TypedReaches.of` holds a `TypedFunction` object; it becomes the unit itself. Warnings are output: a kept unit's warnings
are stored, and the oracles compare diagnostics as well as bytes.

**Process numbers.** Audit of the frontend state:

- Safe as they are:
  - `resolutionReads` (FNV hashes of names);
  - lambda, generated and structure names (functions of content);
  - database revisions (the store is the database).
- Written through tables:
  - fact ids, module ids, `DeclarationId` (inside every `CompilerType`), and IR symbols, types and positions.
  - Types are written by structure: a declaration by name, an anonymous type through a per-segment table, a bound
    monomorph as what it is bound to. The writer raises on an unbound one.
  - Spans are written as anchor plus relative range, never as `SourceFile` plus offsets.
- Not written; reset at load by a stated rule: the change counter, the unit check (`SessionScope.unitCheck`), `aliasUniverseRevision`, and the
  `ModuleState` revision counters. The per-unit revision maps are deleted, since a unit's record states what they
  approximate.
- Never hold across a restart: identity keeps (`ObjectInputs`, `ProgramTypeUses`, `KeptObject`). They miss once and are
  compared by content.
- Prevention by construction:
  - Ids that reach a persisted codec become abstract types that do not unify with `Int`.
  - A persisted value's writer has no untyped `int`: it has `count`, `flag`, `scalar`, `text`, and one method per identity.
  - Each stored record declares one shape, from which write, read, compare and digest come.
  - The IR's existing columns keep their codec and convert as they are touched, not in one sweep.

**Declarations later (F4–F6).** Parsing, canonical forms and declaration typing still run once per restart until:

- module outlines exist (F4: graph and names without a parse);
- declarations are typed on demand per module, and bodies are parsed lazily (F5);
- whole-program declaration loops become per-declaration results (F6).

These are engine slices 3c, 3d and M4c. They lower the live edit floors too, so they are scheduled as latency work that
persistence inherits, not as persistence work.

**Expected.** Self-compile restart about 7 s, against 14.9 (estimate: start-up 1, load 0.4 after L1, declarations 2.4,
declaration typing and publication about 1, assembly and backend 2.2). On a restarted no-op the counters are 0 bodies typed
and 0 functions generated.

#### Part B: seeding and a mapped store

The load is spent converting bodies, not reading files: the identity tables alone (60k strings, 4.3k types, 24k symbols)
read in 0.06 s. The slices remove the cost in order:

- **L1, a directory and lazy values.** The segment gets a section directory on 8-byte boundaries. A load reads the
  directory, the identities and the memo metadata. A value is decoded at its first `value`, a function at the first
  `loadedAt`, a body at the first read of it. Validation reads revisions only. A report counts the bodies decoded per build,
  which names the floors that walk every body.
- **L2, seeding.** One `QueryIdentityTable` interface with `saveSuffix`, `seed` and `remap`. There are two populations:
  - Per-database tables (fact ids, module ids, key ids, the stage facts' texts, function numbers): a database is new when
    it loads, so these always seed. Frontend reads never need translating.
  - Process-wide tables (symbols, types, positions, anchors, declaration ids, strings): seeded by the first store a process
    loads, after a check that the static-initializer prefix matches. Otherwise they are remapped, and the fallback is
    counted.

  A process seeded from segments 1..k writes segment k+1 as each table's suffix, with ids as they are. Only a seeded
  process appends; a remapped one writes the store whole. **The shifted load stays in the gate permanently.** A loader mode
  numbers every table differently on purpose, because seeding would otherwise hide a leaked id until ADR 0005.
- **L3, one block per frozen body.** This is `IR_CORE_COLUMNS` 7(b, c): columns are `Span`s into one owned block, and
  writing and reading are copies. Text pools and the function declaration get fixed offsets into the segment's string
  section, made into `String`s on first use. Exit: the budgets of 7 (write ≤ 1.0 s, read ≤ 0.43 s).
- **L4, the mapping.**
  - `MappedFile` (HashLink: `mmap`, `MapViewOfFile`) behind a `StoreBytes` with two implementations, chosen where the
    storage is declared. The stock-built bootstrap compiler reads the file whole and copies, and stays correct.
  - Loaded bodies are spans with a null owner into the mapping, which is held until the process exits, since bodies outlive
    memos. An edit thaws them as it thaws any frozen body.
  - Lowered HashLink code gets the same per-function lazy treatment.
  - Integrity: a checksum on the header and directory at open, and bounds on every entry. Each value and block carries a
    checksum verified at first use. A failure raises a typed `StoreUnreadable`.

Order: L1 first, since every later measurement includes the 2.9 s; then F1–F3, then L2, then L3 and L4. The design
decision that joins A and B: the frontend tables are per-database, so they always seed, and part A's codecs write ids
through the same tables that L2 seeds.

#### Part C: the store on by default

- **Where.** `<build root>/.haxeon/queries/<identity digest>/`, beside `.haxeon/actions`. Not in the user cache: anchors
  name files by path, and sharing between checkouts is ADR 0005's units. Each directory holds:
  - a manifest (format, full identity, generation, segments with lengths and checksums), replaced by rename as each write's
    commit point;
  - immutable segment files;
  - `lock`;
  - `used`, for eviction.
- **When written.**
  - Server: once no request has followed a build for a pause (`CompilerServer.PAUSE_SECONDS`, the live history's), and
    before it exits or its session drops its compiler; never on a build's path, and once for a burst of edits.
  - One-shot: the compiler answers first, then writes the store. The CLI stops waiting at the response, not at process
    exit, so a one-shot compiler is a server that serves one request.
  - Never written from a failed or rolled-back build.
- **Concurrency.**
  - One writer, holding an advisory lock (`flock` or `LockFileEx`). The runtime has none yet, so a binding is part of this
    part.
  - A process without the lock reads only.
  - A writer appends only at the manifest generation it loaded.
- **Failure.**
  - A version or identity mismatch is ignored and the build runs cold, with no compatibility code.
  - `StoreUnreadable` at open discards the store and builds cold. Mid-build, it abandons the build and builds once more
    cold.
  - An `InternalError` over loaded data is a bug, reported as one; the fallback must not hide it.
  - A discard counter is in the build's report.
- **Eviction.** Other compiler builds first, then least recently used, past a cap or an age. `haxeon clean` removes all.
- **Option.** A typed mode on `CompilerRequest`: `Off`, `Read`, `ReadWrite` with a directory. The CLI chooses the default
  per command; `--query-store=off` opts out.
- **Stages.** D1 is server plain builds (after F3, L1, L2). D2 is one-shot builds (after the write is off the wait path).
  D3 is live sessions (`haxeon dev`), with the hot-reload suites run as build, publish, exit, resume, edit, patch.

**The gate, at each stage** (compiler-guards):

1. `test-store-restart.sh` on the self-compile and the UI app, development and release, seeded and shifted. It requires:
   - 0 queries on the no-op;
   - with the root memo disabled, 0 bodies typed, 0 functions generated, made or lowered;
   - identical bytes and diagnostics;
   - `--check-reuse` clean.
2. The varied-edit run of decision 8. The warm-edit catalogue and the edit-mutation harness, several hundred edits, are
   each built fresh, live and restarted from the previous edit's store, then compared in bytes and diagnostics. Restarts
   come at every edit and at random gaps, seeded and shifted, with `--check-reuse`. The compiler tests' warm-versus-fresh
   mains join with a restart between their builds.
3. Counters: a restarted build's bodies typed, functions generated, and functions made and lowered are at most the live
   session's for the same edit.
4. perf-guard, all parts: the cold build with the store on within noise of off on the wait path (the write measured
   separately, ≤ 5%); new metrics `restart_noop` and `restart_body_edit`; `aot_*_server_live_bytes` not raised without a
   reason.
5. Failure injection (truncate, flip, delete, kill the writer at each step) builds cold to identical bytes with exactly
   one discard. Two processes (a reader during an append and a compaction; two writers) on Linux, macOS and Windows.
6. A soak with the default on for this repository's own builds, with zero discards and zero oracle failures, before the
   user-facing default flips.

#### F0 measurements (self-compile, a loaded machine: ratios hold, milliseconds run high)

- **Release-all.** Every typed body was released after IR assembly, as package code's is, helpers and lambdas included. The
  results:
  - a restart with `--check-reuse`, the edit replay, and 139 programs built live and plain and rebuilt warm (556 builds) all
    pass;
  - 46 of 48 warm-session mains pass. One of the two failures is not a reader: `InferredTypeWarmEditMain` fails the same
    way without the change.

  The one reader of a released body is a kept generated helper (`TypingSession.keptHelper`) published under a module whose
  `typedFunctions` does not hold that object. Its IR is generated again from the emptied body. This is why package code keeps
  helpers' bodies today. F3's product for it is the helper's `ir-generation` value, taken with the unit and never generated
  from the typed body. `LanguageService.indexModuleBodies` reads unindexed typed bodies, but only in sessions that index
  semantics; this waits for D3. The reach sweep, warnings, the semantic index, purity and the function edges read no body.
- **Typing a restart.** Body typing is 89% of typing, and 98% of class bodies. Declarations, signatures and metadata are
  0.2–0.4 s, so keeping units removes nearly all of typing. Parsing is about 60% bodies: function bodies are 70% of the
  parser's time, plus the dependency scan over bodies. That is F5's lazy bodies.
- **Products.** The per-unit maps F3 stores are about 10 MB on the self-compile: `typedReaches` 5.2, `bodyReferences` 3.3,
  `structures` 0.8, `declarationTypeDigests` 0.4, the rest small. The typed bodies a restart no longer holds are 114 MB.
  `irSourceRevisions` had no reader and is deleted. `typedSourceRevisions` answers only "typed at the current revision",
  which a unit's record answers.
- **Digests.** Walking every fact's canonical form once costs 0.2–0.3 s, 10–15% of semantic assembly; hashing all the source
  text is 0.08 s.
- **Identities.** Strings, types, symbols and anchors read in 0.09 s. The 515k positions take 0.56 s, because each is
  interned. Positions must be read per body (lazily) for L1's budget.
- **Order.** Purity's edges are computed from parsed bodies (`PurityInference` over `AstFunction`), never typed ones.
  Specialization names are functions of content. Neither needs anything stored.
- **L1 alone moves the decoding, it does not remove it.** A self-compile restart decodes 35,687 of its 35,958 stored bodies,
  because IR generation compares each retyped function with its stored one. The decoding goes once F3 keeps units without
  typing them.

**F2's mechanism, revised.** `ModuleChangeAnalyzer` already classifies changes by text fingerprints, which hold across
processes. `DeclarationPrints` compares canonical trees, which need the previous tree. Rather than two walks kept in step,
F2 makes the canonical comparison a 128-bit digest of each fact's canonical form, used the same way live and after a
restart. A changed module's facts are digested and compared with the stored digests, so no previous tree is needed. The
fingerprint maps' classification then reads the moved facts. A collision at 128 bits is not a practical risk (rustc's
fingerprints rest on the same width), and `--check-reuse` still rebuilds every reused result. The live cost is the digest of
the edited module's declarations, which the comparison walked anyway.

**F2 as landed.** Each fact's print is a 128-bit digest (`WideDigest`, MurmurHash3's x86 128-bit mixing) of its
canonical form, made by `CanonicalDigest`, which is generated from the comparison it replaces; the comparison is deleted.
The facts keep each module's prints (`ModulePrints`), not `ModuleState`, since prints move forward with the facts. A
file's text is a print too, for the snapshot fact. The facts and the prints are a persisted kind; unit records are not
(F3). A self-compile restarted from its store moves no fact (36,275 cold), which `test-store-restart.sh` requires.

**The fingerprint maps, re-based.** `ModuleChangeAnalyzer` and the ten fingerprint maps of `ModuleState` are deleted. Of
what they classified, two answers had readers. The last build's semantic program is reused while no declaration changed
since it was made: `DeclarationFacts.declarationsChangedAt`, set by a move of any fact but a body, a file's text or an
inferred answer, and by a move of a body its function leaves its signature to, which `DeclarationPrints` tags
(`SIGNATURE_SOURCE`), as the fingerprint of such a signature read the body's text. The graph is reused while the reached
modules' dependencies are the same, as before; a module analyzed again since has new dependency lists, and only its
classes are compared for the initialization order. The registry of runtime types is declared from `ModuleAnalyzer`.
The self-compile writes the same bytes; the UI server's live data falls 5.2 MB (1.6%), which takes back the prints' cost.

**F1 with F3's codecs.** The typed writer (`count`, `flag`, `scalar`, one method per identity) is made for the codecs F3
adds, which are the first that write frontend values; the existing codecs convert as they are touched.

**What F3 must store, measured.** A probe that kept every released function's header but replaced its argument and
result types fails the edit replay under `--check-reuse`: the program's type uses (`ProgramTypeUses`) are made again from
kept functions' types. A loaded unit therefore needs its header's types, and F3 starts with a codec for `CompilerType`
by structure: a declaration by its name (`DeclarationId` is an interned name), an anonymous type through a per-segment
table (a typedef's fields can name the typedef), a bound monomorph as what it is bound to, and an unbound one an error.
F3's slices: (a) the type codec, round-tripped over every typed function of the self-compile (landed: the self-compile's
27,055 functions and its classes' fields give 85,609 types, none unbound, all read back equal; 1.06 MB in one segment,
written in 18 ms and read in 15); (b) `ModuleUnits` in
memory, replacing the per-module maps; (c) the unit records and `ModuleUnits` persisted, a restart restoring them; (d)
`build-result`.

**F3 (b) as landed.** `ModuleUnits` holds one record per function a module holds (`ModuleUnit`): the typed function, the
revision it was typed at, whether its body was typed, its key path uses, its IR, whether it waits for its IR, and the
objects it made. It replaces the seven maps keyed by function name (`typedFunctions`, `typedSourceRevisions`,
`typedBodies`, `keyPathUses`, `irFunctions`, `pendingIrFunctions`, `madeObjects`); the revision and the two flags share
one word. The products keyed otherwise (`inferredSignatures` by function key, `declarationTypeDigests` by declaration,
`typingWarnings` by source function or field initializer, `structures` per module) stay where they are, as F3 (c) stores
them beside the units. Loops read the unit map in place: an iterator over one part of each unit allocated an entry per
unit and cost 13% of a no-op rebuild. The UI server's live data falls 1.6 MB (`ModuleState` 13.55 to 11.98 MB). It stays
0.23% over the live baseline, through F2's stored prints. Re-basing the fingerprint maps onto the facts takes back what
those prints cost.

**Open for review: what a restart types against.** The warm typing path reads more than units. `retainedFromPrevious`
returns nothing without the last build's `TypedProgram` (`SessionState.lastTypedProgram`), and the typer reads that program
in four places:

- `cachedMetadata` (a body-only edit): every declared class's typed entry, whose unannotated fields keep the types they
  were typed with (`classesToRefresh`, `seedFieldTypes`) and whose native layouts are bound again;
- `takeFromPrevious`: the enum specializations (`enumRepresentations.restore`), the generic owner aliases, the specialized
  owners asked for again, and the generated classes no source declares (key path caches, adapters), copied over;
- `genericOwnerAliases` while specializing owners;
- the previous `SemanticProgram`, only for the names of the classes it declared (a removed declaration is not a generated
  class), and for `sameDeclarations` when deciding whether a body-only edit can keep the declarations.

"A body edit takes the existing declaration-edit path" therefore holds only once these can be had without the previous
program objects. The proposal: each of them becomes a per-unit product, kept where the unit's other products are and
stored with them by the type codec (F3 a):

- a declared class's and enum's typed entry, as the product of its Shape fact: a restart reads it where a live build reads
  `lastTypedProgram.classes`, and a declaration whose Shape fact moved drops it;
- a specialized owner, as `ownerSpecializations` already keeps it, with its alias;
- an enum specialization and a generated class (key path cache, adapter), as a unit with a record like a helper's, kept
  while nothing it read moved;
- the previously declared names, from the declaration facts (a Shape fact that existed), and `sameDeclarations` from the
  prints, which already answer it.

`lastTypedProgram` and the previous `SemanticProgram` then leave the warm path: a live build and a restart differ only in
where the per-unit products come from, and the typed program becomes something a build assembles, not something the next
one reads. This is the second option of two: the first, storing the whole `TypedProgram`'s class and enum lists as they
are, keeps a whole-program object as the input of a per-unit build and is not taken. It changes the typer's retention,
before F3 (c) is built.

**F3 (c) as landed.** The typer reads `TypedDeclarations`, the last build's classes, enums, interfaces, natives and
owner aliases, where it read `lastTypedProgram`. Its kept declarations and `retainedFromPrevious` take only that, so a
warm build reads no typed function body of the last build. A declaration retention keeps is one a specialization or a
generated type name marks. The previous `SemanticProgram` and the declared parameters leave the warm path.
`StoredModules` ("module-units") stores, for each module:

- the source text's hashes;
- the static-extension key;
- the units, as released headers with their typed-body flag and made objects;
- the products kept beside the units: inferred signatures, declaration type digests, warnings, body references and
  structures.

The IR stays the `ir-generation` kind's, by symbol. One session record holds the generated declarations: generated classes
whole, enum specializations by origin and arguments, and the owner aliases. If a generated class is not storable, nothing
is restored. `DeclarationFacts` now stores each unit's record (what it read), so a restored unit is typed again only when
something it read moves. This is the rule a live session follows. A record that names a read the process does not have is
dropped.

Restoring is lazy. A build restores a module the first time it reads it, after `beginBuild`, under four conditions:

- the session has no units for that module;
- the text hashes match;
- every file a stored span names is the current file;
- every unit that had a record still has one and has its IR.

The session-wide generated declarations serve as history for retention. When an edit changes a file they name,
`ModuleRecordReader.forPreviousDeclarations` bounds their old spans to the current file and marks the sources as
changed. The restart must recompute declaration prints and check dependencies before reusing work. Unchanged
modules can still restore their own records under the four conditions above. A missing file still rejects the
shared record. This exception applies only to the previous generated declarations.

A span in an older snapshot of a file the session holds is written in the current text, clamped, because live warm edits
leave such spans in carried key path caches. An adapter kept unchanged is owned through its carried class's method, which
fixed a latent "no source module owns" error in live sessions too.

On the self-compile, a restart restores 737 of 967 modules and types no function: 17.5 to 11.1 s, and peak 2.88 to
2.37 GB. The output is byte-identical. Three things are left open:

- The restart still decodes nearly every stored body (36,002 of 36,270), because the IR stages read them.
- The first save after a restart writes the restored modules again (a 30 MB segment). Change detection is by object
  identity, and restoring makes new objects.
- F3 (d), the stored build result.

**F3 (d) as landed.** `BuildResults` ("build-result") keeps one record per store: the last one-shot build's result. The
record holds:

- the entry and the absolute output path;
- every module file the session held, by path and content hashes, with the embedded texts its parse read;
- the digest of every file named after the output (`<output>` and `<output>.<suffix>`);
- the built modules' warnings after their suppressions and before the request's rules.

Everything else a build reads (options, target, defines, roots, exports, interfaces) is in the store's identity. A one-shot
build (`CompilerDriver.compileOnce`) asks for the stored result before the store is loaded. It reads only the build-result
section of the newest segment (`QueryDatabase.storedSection`), with no Compiler. When all of these hold, it reports the stored
warnings at the rules' levels and compiles, loads and writes nothing:

- the request writes only its output (not live, no IR, inputs report, FFI header, baseline or HL/C output);
- the record is for this entry and output;
- every module file, embedded text and output file holds.

The compile server keeps compiling its first build, since it needs that build's state for the next edit (D1).

The input kinds now persist as fingerprints (decision 4), so memos that read an input stay valid across a restart. Before, a
restart set every input as new. The session-wide inputs (options, target, configuration, exports, source roots, FFI sources)
are set as a whole when a build starts (`BuildInputs.settle`). A session that gives them in another order, or gives a default
first, then starts no revision for a value the build reads unchanged.

A no-op build no longer writes a store segment:

- the stored declarations compare by what the store holds of them, because a build makes its enum specializations' entries
  again;
- `publishFunctions` no longer copies a module's state for a function the module holds unchanged.

On the self-compile, the restarted no-op takes 2.0 s and 0.66 GB, against 11.1 s and 2.4 GB for a restart that restores the
modules. The answer takes 0.78 s, most of it reading the newest segment (here the whole store) for one section; the VM's start
takes the rest.

**L2 as landed: the shifted load only.** Measured on a compiling self-compile restart, the load translates ids lazily, once
per entry a body names (`IrIdentityReader`): 93k strings, 21k symbols, 14k anchors and 4.7k types, 77 ms in all against a 9 s
restart. Seeding would save under 1.5%, at the cost of a prefix check on every process-wide table and a second write path,
so it is not built. The load's cost is elsewhere: the IR function table decodes every header eagerly and copies every body's
bytes (340 ms, 234 MB), and the lowered-code, inliner and fact-name memos take most of the rest. That is L3's and L4's.

The shifted load is built, as the exit asked. `--shift-store-ids` (`CompileOptions.shiftStoreIds`, left out of the session's
key) takes ids in every identity table before a load:

- the process-wide ones: symbols, types, anchors, positions, declaration ids;
- the database's: facts, modules.

Each table then numbers its entries otherwise than the writer did. A fresh process otherwise numbers them as the writer did,
which hides an id one process gave that the store holds. The gate's restarts use it permanently: `test-store-restart.sh`,
`test-edit-replay.py --restart` and `StoredModulesRestartMain`. All three pass with it; no leaked id was found.

**D1 as landed so far: integrity and sharing.** Each segment holds a checksum of its bytes after the version
(`SegmentChecksum`, eight 32-bit lanes; native in the runtime, mirrored in Haxe for the interpreter). Opening a segment
that fails it, or one cut short, throws `StoreUnreadable`. A session then reports `query store discarded`, removes the
store and builds without it. A one-shot answer over such a segment answers nothing. Other errors over a segment that read
whole are the compiler's and are not caught. A segment of another format or version is passed over, as before.

Processes share a store through its lock (`store.lock`, the runtime's `flock`/`LockFileEx` lock), held only to read the
segments and to write one. The manifest of Part C is not built, because each segment carries its own checksum and its
rename is the commit point. The segment number is the generation: a session keeps the number of the last segment it
loaded or wrote, and writes a segment of what changed only when that is still the store's last. Otherwise, as at the
compaction limit, it writes the store whole. Since format 10 a segment is streamed to its file as it is written: a prologue (the magic, the version, the
checksum and where the trailer starts), the body, then a trailer with the header and the name table, which are known only at
the end. A section's length is written back into the file, and the checksum is taken over the file before its rename, so a
whole store is never held in memory. A store held past a minute is passed over, and the build runs without it.
The checksum adds about 50 ms to the self-compile's answer. Two processes building into one store in turn, twelve rounds,
wrote the bytes a build without a store writes, with no discard. Every byte is read and checked when the store opens, so
the mid-build case of `StoreUnreadable` waits for L3 and L4's lazy reads.

**D1 as landed: the store on for compile-server builds.**

- **Mode.** `CompilerRequest.queryStore` is a `QueryStoreMode`: `Off`, `Read(directory)` or `ReadWrite(directory)`, given
  as `--query-store=DIR`, `--query-store-read=DIR` or `--query-store=off`. A `Read` session loads the store and never
  writes it.
- **Location.** The directory is a root. Each store identity has its own store in it, named by the identity's checksum,
  so builds of another configuration or compiler build never replace each other's store. The CLI gives the compile
  worker `--query-store=<build directory>/.haxeon/queries`, unless the command names a store or is live
  (`CompilerClient.withQueryStore`). `haxeon build --query-store=off` opts out, as the self-hosted bootstrap does.
  `haxeon clean` removes the build directory, the store with it. One-shot builds (D2) and live sessions (D3) stay off.
- **Eviction.** After each write, the other stores under the root that were not read or written for 14 days (their
  `used` stamp) are removed, then the least recently used past 2 GB, each under its lock.
- **Only what changed is written.** A module record and the declarations record are stored with a digest of their
  values, texts by their characters. A save compares a module the build replaced or restored against that digest. A unit
  record set again to the same reads (compared as sets, since a restarted process numbers facts otherwise) keeps its
  revision; so do module prints made again to the same entries. A no-op build writes nothing. A restarted no-op still
  writes about 90 KB on a small console project: the IR of the `__init` units, which a restart types again (the
  type-owned helpers work), and each kind's key list, which every segment carries until L4's mapping.
- **Cost.** Measured as perf-guard measures `tests/perf/small-project` (performance cores, serial marking), with the
  store on and off: the cold build on the VM takes 3.1% more instructions (10.33G against 10.02G), the check 0.5% more.
  The build's cost is the save after the response, about 9 ms there. Half of that is encoding the IR bodies, which
  L3's packed bodies remove. The worker's start checksums the compiler program in the runtime, since naming the
  store's identity in Haxe cost 40 ms. The self-compile server's live data is 876 MB, 2.8% above the baseline, within
  its tolerance. No baseline was raised: with the store off, this machine counts about 3% above the shared baselines,
  and CI counted main 2% below them.

**Toward L3: the write.** A segment is written to its file piece by piece: the writer keeps its body in chunks that it
never copies into one buffer, and the checksum is taken over the pieces. An IR body is counted, laid out and written in one
pass where the writer keeps it, with no column per section and no buffer of its own; the segment's identity table follows
its bodies, whose writing fills it (format 6). The same writing gives a body standing alone (`IrBodyCodec.encode`, which
the IR digest reads), the same bytes as before. The self-compile's cold save went from 5.8-7.1 s and 1831 MB allocated to
3.75 s and 723 MB.

**L3 as landed: write and read as copies, not packed.** A stored body is read as its columns: each section is copied
into its column in one block copy, the columns that hold ids are translated in place, and the body derives its links,
operand starts, block bounds, value rows and opcode set in one pass (`IrBody.ofColumns`), with no builder. Pool entries
keep their stored indices. On the self-compile:

- **Write.** The bodies take 1.3 s of a 3.75 s cold save, against the 1.0 s budget. Two thirds of that is identity
  translation: about 3.2 million lookups of value and binding names by their text, about 0.45 s, then symbols and
  positions. A marker for the generated `v<id>` names saved under 0.05 s (they are a fifth of the lookups), and a map by
  string identity in front of the text map saved nothing; neither was kept.
- **Read.** The bodies a restart decodes take 1.04 s, down from about 1.2 s, against the 0.43 s budget. A quarter of that
  is interning their positions, nearly one per row; the column copies and the derived columns are about a quarter more.

Packing a body's columns into one block is not built: it would replace about ten block copies with one on the read and
change nothing on the write, where translation is the cost, so it cannot reach either budget. The budgets need ids that
are not translated: positions and texts seeded from the store (L2's seeding, rejected when only the lazy table reads were
measured, before the per-row position interning and name lookups were), or bodies read where they lie in a mapping (L4).

**L4 so far: keys by meaning, then the mapping.** Keys are written as what they denote (decision 3, format 7), and a
segment's names are decoded only when first read. On HashLink a segment is mapped read-only (`__store_map`: `mmap`,
`MapViewOfFile`) and held until the process exits; bodies are read from the mapping, not from a copy of the file. The
stock-built compiler reads the file whole. A whole segment is named `NNNNNNNN-ID.whole.segment` and one of
what changed `NNNNNNNN-ID-ID.segment`, with the id of the segment it was made from, since a store that is discarded or
evicted numbers its segments from 1 again: a read starts at the newest
one and removes the files it replaced, and a removal that fails is left for a later read, since Windows deletes a mapped
file only once no process maps it. On the self-compile's restart the load went from 2.0 s to 1.65 s and allocation from
2.93 GB to 2.53 GB. An inlined form the store holds decodes its body when first read, with whether a caller may splice it
stored beside it (format 8): the inliner's memo load fell from about 0.2 s to near nothing, and a restart decodes only the
forms it splices into callers it rebuilds.

**Opcode queries on restart (format 59).** A shared body's compact header ends with the three 32-bit words of
`IrBody`'s opcode set. Both writers copy the same conservative set. A clear bit rules out the opcode, so
`IrFunction.mayContain` can answer a pass's eligibility check without decompressing the body. A set bit still leaves
the pass to check its memo and facts as usual. Once any reference has decoded the shared body, subsequent queries
use its in-memory set. The cost is 12 bytes per distinct stored body. The standalone IR body format is unchanged.

Lowered HashLink code is not read lazily: a restarted build writes every function's section, so every lowered function is
read in the same build and laziness would only move the cost. It pays once a restart reuses written sections from the store.
Function headers are likewise read by the IR program's assembly for every function. Left: integrity checked on the header and
directory at open and per block at first use, in place of the whole-file checksum (about 0.1 s of the load, and every page of
a mapped segment touched).

What a restart costs now is mostly not the load (about 1.7 s of a self-compile restart): parsing every reached module
(about 1.8 s), the declaration typing and retained-state rebuild (about 1.2 s), declaration prints, canonicalization and
purity (about 1.0 s), the IR program's assembly and stage list (about 1.9 s), and the HashLink assembly and section writing
(about 2.1 s). Those are F3–F6's: results persisted so a restart neither parses nor reassembles what did not change.

#### Slices

| # | Slice | Exit |
|---|---|---|
| F0 | Measure: release every body (and helper) in a scratch copy and run the warm-edit catalogue, replay and programs under `--check-reuse`; split declaration and body typing; digest cost; `ModuleUnits` size | each failure is a reader F3 must give a product to |
| L1 | Directory and lazy values | load under 0.4 s (estimate), restart oracle unchanged |
| F1 | Id types at the codec boundary, typed value writer, one declared shape per record | an id passed as a scalar does not compile |
| F2 | Fact digests, persisted build inputs, fingerprint maps re-based and deleted | restarted no-op moves 0 facts; a restarted edit moves the same facts as the live edit |
| F3 | `ModuleUnits`, unit records persisted, IR generation verified by reads, `build-result` | restarted no-op types 0 bodies and generates 0 functions; edit counts equal live |
| L2 | Seeding, shifted load in the gate | 0 ids translated when seeded; the shifted run passes the same oracle |
| D1 | Default on: server plain builds (landed) | the gate |
| L3, L4 | Packed bodies, then the mapping | budgets of 7; live bytes at or below baseline |
| D2 | Default on: one-shot builds | the gate, with the write off the wait path and after the build's last collection, the cold peak (pages only, `HL_GC_CENSUS_PAGES_ONLY=1`) not raised |
| D3 | Live sessions | the gate, with resumed live history |
| C1 | Contributions persisted (decision 9): `QuerySummary` stored; retention entries and type mentions, then the walk's edges, as unit-keyed kinds | restarted no-op decodes 0 stored bodies |
| C2 | `IrContributionMemo` users, prints and purity, then the IR program's assembly, onto the same model | the six mechanisms are two; restart counts equal a live no-op's |
| C3 | Sections reused from the store; HashLink reachability from C1's walk | a restarted no-op encodes 0 sections |
| I1, I2 | Local tables, then seeded symbols and types with generations; per-block integrity | 0 ids translated when seeded; `--shift-store-ids` passes |
| F4–F6 | Outlines, declarations on demand, per-declaration results (latency work) | a restarted edit's cost approaches the live edit's |

#### Recommendations on the open decisions

1. Decision 8 at D1: units must equal live (bodies typed, functions generated). Declarations recomputed once per restart
   are allowed until F5, and their counters are reported. Holding the default until F4–F6 land would put months before
   any gain.
2. One-shot builds in CI: `Off` unless a cache step restored a store (then `Read`). The CLI returns at the response.
3. `haxeon check` gets a store (it is a build). The language server waits for D3.
4. Eviction: 2 GB per build root, 14 days.
5. Positions after seeding: build the interning hash at the first new position and measure, before adding a stored hash
   section.
6. Per-value checksums verified in every build. A wrong build costs more than a few percent of the lazy reads.
7. The stock-built compiler copies instead of mapping, permanently: it is the bootstrap, not what ships.

#### Store write compaction (format v14–v16)

Profiling a cold self-compile store write (originally 5.16 s for 339 MiB on the HL VM) showed two main costs: encoding ~643k
per-function stage memos across 87 kinds (3.10 s, ~95% untouched pass-throughs) and encoding 47.4k `IrBody`s (1.53 s, 193 MB:
~85 MB from `ir-generation`, ~53 MB from `inliner` cleaned bodies, ~25 MB from `inliner` spliced forms, and ~30 MB from all
other pre-inliner passes combined).

Landed in formats v14–v16 without changing any restart invariant:

- **v14:** Section lengths moved to the trailer and `trailerAt` to the final 4 bytes so streamed segments compute
  `SegmentChecksum` in one pass during `append()` (no backward `seek` or full-file re-read), write-side `QueryNames` caching
  (`QueryStoreWriter.writeNamed`), chunk-batched `ints()`, one reused `IrBodyCodec` with a fused row+position loop across
  `IrFunctionTable.save`, and pooled `consultedObjects` in `IrInliner`.
- **v15:** One-shot `--query-store` builds (`CompilerDriver.compileOnce`) release tokens, ASTs, semantic models and canonical
  declarations after typing; `IrStageQueries` uses O(1) `partNamesByKey` and compact `INPUT_SAME` pass-through encoding
  (omitting `IrFunctionTable.versions` entries for unchanged functions).
- **v16:** `IrFunctionTable` indexes functions by dense `IrFunction.version` (`Array<Int>`) instead of `ObjectMap`;
  `ComputedQueryKind` packs dense key presence and uniform revisions / empty reads into a single tag word per memo; unparted
  `IrStageQueries` share `IrStageMemos.functionKeyIdentity` directly without a per-key part flag.

Next if further cold store-mode reduction is needed: checkpointing `IrPipeline.target` at entry and exit (collapsing 12
target-stage kinds and ~4,500 intermediate bodies while keeping `IrPipeline.assembly` walk/summary versions intact), and
optional per-body LZ4 block compression (`portable.Lz4`, §6) to shrink disk footprint while keeping lazy per-body decoding.

#### Slice F5: Per-module source `TypedDeclarations` (F5.1 landed, F5.2 handoff)

F4.1 and F4.2 moved module graph resolution, `ProgramNames`, `StaticExtensionTable`, and `SessionState.executableEntryPoint`
onto persisted `ModuleOutline`s so unchanged modules stay unparsed through `resolveGraph`. The remaining consumers that still
require parsing and canonicalizing every module on restart are in `SemanticAssembly.run` and `FrontendCompilation.typeProgram`.

**F5.1 as landed:**

- `ModuleTypedDeclarations` (`src/compiler/types/TypedDeclarations.hx`) extracts per-module source-declared headers (`classes`
  with field types, native layouts, and declaration-level method signatures without expression bodies; `enums` with case
  parameter types; `interfaces` with bases and method signatures; and `natives`) from committed `TypedDeclarations` using
  `ModuleOutline`. Generated classes and specializations stay in the session-wide `StoredDeclarations` record.
- `StoredModules` persists each module's `ModuleTypedDeclarations` at the tail of its module record (`writeModule` /
  `readModule`) so `restoreOutline` stays unchanged, restores it onto `ModuleState.typedDeclarations`, and verifies it under
  `--check-reuse` in `FrontendCompilation.typeProgram` when no unit is invalidated.
- Synthesized instance-initializer constructors appended only when a class body is typed are normalized out of the class header
  (they live in `ModuleUnits`), keeping the module record digest identical across cold and restarted no-op builds.

**F5.2 as landed (store format v21 — `modules parsed: 0` on settled restart):**

- `StoredDeclarations` persists full specialized class and enum headers (preserving `ProgramTyper`'s declaration order),
  `ProgramPurity` answers (`pure` / `noReturn`), `StoredTypeDescriptor` records (`TypeDescriptorContents` + `Std.isOfType`
  nominal arities), declaration-level `TypedAnonymous` structures, `lifetimeGroups`, `nativeOrder`, and session build metadata
  (`moduleOrder`, `entryModule`, `nativeAbiTarget`, `demandRoots`). Per-module records also persist `TypedField` metadata
  names, `hasStoredInitializer`, and `SourceFile` declaration anchors (`SourceFile.anchorDeclarations`).
- When every module in a restarted build is unchanged from the loaded store (`StoredModules.canSettleWithoutParse`),
  `SemanticAssembly.run` skips `ensureParsed` and canonicalization, populates `SessionState.declarationOwners` and `owners`
  from `ModuleOutline` + `ModuleTypedDeclarations` + `ModuleUnits`, and `FrontendCompilation.typeSettledFromStore` assembles
  `TypedProgram` directly without running `SemanticProgram.analyze` or `Typer.type` (`modules parsed: 0`, `typing: 0 ms`,
  byte-identical output, gated in `tests/integration/test-store-restart.sh`).
- Under `--check-reuse`, `FrontendCompilation.typeProgram` still parses and verifies `assembleSettledTypedProgram` against
  fresh typing (classes, enums, interfaces, natives, anonymous types, and `ProgramFacts`).
- **Zero stored-body decodes on restart (store format v22, C1/C2 completion):** Persisted `IrEntryPrune.INITIALIZER_SUMMARY`
  (`entry-prune-initializer`) and memoized `withoutCalls` via `IrDerivedHelpers` (eliminating 50 decodes), reused stored
  `classOf`/`isInstance`/descriptor-initializer/`__init` functions in `FrontendCompilation.assembleTables` on settled restarts
  (eliminating 18 decodes), and memoized `cNativeCalls` and `__entry` in `IrProgramAssembler.finish` via
  `IrDerivedHelpers("runtime-surface")` (eliminating the final decode). A plain restarted self-compile now parses **0 modules**
  and decodes **0 of 48,515 stored bodies**, gated permanently in `tests/integration/test-store-restart.sh`.
- **Layered read-only base store (`--query-store-base=<dir>`, ADR 0005 bridge):** `CompilerSession` splits store identity into
  a shared target/ABI/options/stdlib/FFI prefix (`baseIdentityOf`) and a project-specific suffix (`entry`, `roots`, `paths`).
  When a project's own `--query-store` has no segments yet, `--query-store-base` seeds the new database via prefix-matched
  read-only loading (`QueryDatabase.load(..., prefixMatch = true)`), restoring unchanged stdlib/shared modules without ever
  modifying the base store and writing a self-contained project store at save time (`StoredBuildResultMain.testLayeredBaseStore`).
- **F5.3 foundational slice as landed (store format v23 — fast restarted 1-file body edits):**
  - Persists a 128-bit `WideDigest` of `ProgramNames.universe` (`LastBuild.aliasUniverseDigest`) in `StoredDeclarations`.
  - When a restarted build has the same alias universe and entry module, `SemanticAssembly.run` skips `DeclarationPrints.update`
    for unchanged restored modules whose prints already live in `DeclarationFacts`, and `FrontendCompilation.parseReached`
    preserves restored outline dependencies/reads instead of re-running `addTypeDependencies` and `ModuleOutline.of`.
  - When no declaration fact moved (`facts.declarationsChangedAt < facts.revision`), `FrontendCompilation.typeProgram` assembles
    restored `ModuleTypedDeclarations` for unchanged modules as partial `keptTyped` (`unkeptSources` names only edited files)
    and passes them to `ProgramTyper`, skipping re-typing and re-validation of unchanged class/enum/interface/native headers
    and reusing stored static initializer IR in `bootFunction`.
  - Verified on a real restarted 1-file body edit (`CompilerDriver.hx`) on the compiler's own sources: `frontend` dropped
    2,335 → 1,622 ms (-31%, `contribution-rebuild` 886 → 218 ms, -75%), `typing/lowering` dropped 970 → 718 ms (-26%,
    `metadata` 191 → 22 ms, -88%), total compile 6,047 → 5,270 ms (-13%, wall 9,651 → 8,743 ms) with byte-identical output.
- **Next F5.3 follow-up (lazy parsing on restarted edits):** Extend `DeclarationIndex` / `SemanticProgram` to materialize
  unchanged modules on demand from `ModuleTypedDeclarations` + `ModuleOutline` so a restarted 1-file edit parses only the
  edited module and its lazily inspected dependencies.
- **What a restarted edit still parses:** a changed module is typed whole, and typing a call parses the callee's module for
  its signature, so the count follows the edited file's fan-out: an edit of the dispatcher `cli.CompilerExecutable` parses 24
  modules, one of `compiler.query.Digest` 4. Fewer needs signatures from the store, which keeps no canonical declarations.
- **Default arguments:** a caller that omits one reads the place, text and canonical form of the declaring file's defaults
  (`DeclarationPrints.defaultPlaces`), not the file's text, so a body edit after them types no caller again.
- **What keeps a restarted edit lazy:** that no *declaration* changed, or only functions did (below). A unit the edited module can no longer give (the body of
  a generic's specialization) is a unit to make again, for which its readers' modules are parsed. An enum's members are printed
  without positions, so text above an enum changes none.
- **Purity answers of an edited body:** a restart restores the program's purity answers, and an edited body can move one, whose
  readers are then typed again (`ProgramPurity.updateRestored`). The stored nodes that read what changed are walked again, loading
  the declarations they name alone (`LoadedDeclarations`), and the fixpoint is settled over the stored graph. The build loads the
  whole program only when an answer something read moved. A compilation unit's artifact holds its modules' nodes for this.
- **Functions added or given another signature:** the units' records name what read a changed function, so a restart loads the
  edited modules and those readers' modules, checks and types again the declarations among them that read it, and keeps the rest as
  the store has them. It loads the whole program when the change reaches what no reader names
  (`SemanticAssembly.onlyFunctionsChanged`, `ProgramPurity.updateRestored`): a native, an accessor, a new constructor, a method that
  joins an override family, a generic class's changed method, any member of an interface or an abstract, a function gone, or a
  library's.

#### Slice C3 & Lazy Store Loading (format v24)

- **Slice C3 as landed (store format v24, `d79236f81` — `sections encoded: 0 of 911` on restart):**
  - `StoredHlSections` (`hl-sections`) persists `HlSectionWriter`'s encoded per-module HashLink bytecode sections in the
    query store, reading them back with zero-copy `bytesInPlace()` views directly out of the mapped segment.
  - Each section is validated by a 128-bit process-ID-free `HlSectionFingerprint` so unchanged modules reuse their stored
    sections across restarts without re-encoding or depending on process-local indices.
  - Permanently gated in `tests/integration/test-store-restart.sh` (`sections encoded: 0 of 911`); on the self-compile
    restart, `patch` dropped 4.5× (`1,063 ms → 233 ms`).
- **Lazy per-kind & per-table loading (`78a13467a`):**
  - `QueryDatabase.load` defers per-kind `loadKeys`, `loadMemos`, and `finishLoad` as well as `IrFunctionTable` and
    `HlLoweredStore` table loading until a kind or table is first accessed on demand, so a restarted build that skips
    stages or reuses stored sections never materializes untouched kinds or tables.
  - On the self-compile restart, `prepare` dropped 5.2× (`1,217 ms → 232 ms`) and `prepare-bytes` dropped 8.1×
    (`647 MB → 80 MB`).

#### Cold-save compaction & codec fast path (format v28)

- Auditing a cold self-compile whole-segment save (`4,870 ms`, `323.8 MB` for `53,335` stored IR bodies) showed `ir-functions`
  (`2,394 ms`, `142.2 MB`: `IrBodyCodec.writeSharedCompressed` `2,288 ms` with `100%` unedited compacted bodies, `IrIdentityWriter`
  `28.3 MB` uncompressed of which `21.9 MB` is `POSITION_TABLE`, and `614,574` un-deduplicated version entries = `4.9 MB`) and
  `hl-lowered` (`343 ms`, `75.9 MB` uncompressed) as the two largest cold-save costs.
- Landed in format v28 without changing any restart invariant (`0` parsed, `0` sections encoded, `0` stored bodies decoded on
  settled restart; `1` retyped / `17` parsed on 1-file body edit; `--check-reuse --shift-store-ids` byte-identical):
  - **Per-function LZ4 compression of `hl-lowered`** (`HlLoweredStore`) with reused scratch buffers and debug-location dedup map:
    `hl-lowered` shrank `75.9 MB → 38.1 MB` (`-49.8%`, `2.0×` smaller) while keeping lazy per-function decoding.
  - **LZ4 compression of the shared `IrIdentityWriter` table** in `IrFunctionTable`: `28.3 MB → 11.0 MB` (`-61.0%`, `2.56×` smaller),
    untouched on settled restarts due to lazy table loading.
  - **O(1) stamped deduplication of `IrFunctionTable.versions`**: `614,574 → 49,883` entries (`-91.9%`, `-4.5 MB`, `45 ms → 2 ms`).
  - **Compacted (`!body.edited`) fast path in `IrBodyCodec`** (bulk `writeTo` block copies for 6 columns and flat `0...rows` pass)
    plus `IrColumn`-backed `IrIdentityWriter` tables, `IdIndices.resize`, and symbol-indexed `generatedReasonSymbol()` caching:
    `IrBodyCodec.writeSharedCompressed` dropped `2,288 ms → 1,984 ms` (`-304 ms`, `-13.3%`).
- Overall on the compiler self-build: whole-segment size dropped **`323.8 MB → 264.3 MB` (`-59.5 MB`, `-18.4%`)** and cold-save
  wall time dropped **`4,870 ms → 4,497 ms` (`-373 ms`, `-7.7%`)** (including `blockChecksum` + stream I/O `253 ms → 194 ms`).

#### ADR 0025 §9 completion: persisted `ProgramPurity` edges and `DeclarationPrints` scope (format v29)

- **Persisted per-module `ProgramPurity` (`StoredPurity`, kind `"program-purity"`):**
  - Persists each module's `ProgramPurity` dependency nodes (`name`, `role`, `revision`, translated `reads`, and callee
    `dependencies`) in a lazily loaded `QueryKindBase` (`supportsLazyLoad() => true`), so settled and lazy body-only
    restarts pay zero load cost and write no delta.
  - On a restarted signature, add-module, or remove-module edit, `ProgramPurity.solveAnew` verifies restored nodes via
    `DeclarationFacts.currentSince(entry.reads, entry.revision)` and installs unchanged modules' nodes directly without
    re-walking their AST bodies.
  - Persists `@:pure`-annotated function keys (`annotatedPure`) in `StoredDeclarations` so purity/no-return changes across a
    restart properly invalidate callers in unchanged modules.
- **Persisted `DeclarationPrints` scope & restart retraction:**
  - Persists per-module `ModuleState.canonicalScope` in `StoredModules` so restarted edits in the same alias universe keep
    `sameScope = true` and skip re-walking unchanged function bodies and field initializers in `DeclarationPrints.update`.
  - Uses persisted `LastBuild.moduleOrder` in `SemanticAssembly.moduleSetFacts` and `reachMayDrop` so modules
    removed across a restart properly retract their persisted `ModulePrints` and move their facts.
- With `QuerySummary`, `IrContributionMemo`, `IrWalkMemo`, `ModuleFunctionEdges`, `DeclarationPrints`, and `ProgramPurity`
  all persisted, **ADR 0025 §9 is complete**.

#### Universal read-only `mmap` & FlatBuffers-style lazy `NameTable` (format v30)

- **Read-only `mmap` across all HashLink builds (`native/runtime/store.c`, `portable.StoreNatives`, `QueryStoreFiles`):**
  - Previously `QueryStoreFiles.segment` mapped segments only under `#if (haxeon && hl)` (where `haxe.io.Bytes` is `realtime_bytes`),
    falling back to `File.getBytes` on stock-Haxe-built HashLink binaries (`#if (hl && !haxeon)`), which eagerly read the entire
    ~265 MB segment onto the GC heap.
  - Factored `store_map_open` in `native/runtime/store.c` (`mmap(PROT_READ, MAP_PRIVATE)` on POSIX, `CreateFileMappingW` /
    `MapViewOfFile` on Windows, GC-finalized `store_mapping` unmapped via `store_unmap`) and exposed `__store_map_raw`,
    `__store_mapping_data`, and `__store_mapping_size` for `portable.StoreNatives` (`MappedBytes extends Bytes` holding the
    finalized `store_mapping` owner). `QueryStoreFiles.segment` now maps segments read-only on all `#if hl` builds (both CLI
    `read` and LSP lock-free `readOnly`) with safe fallback to `File.getBytes` for empty files, failed mappings, or non-HL targets.
- **FlatBuffers-style offset-table `NameTable` & lazy paged `NameTableReader` (`QueryStoreFormat`, `QueryStoreIdentity`, `QueryStore`):**
  - Replaced the trailer's interleaved `[len, utf8, ...]` name table with a packed `count + 1` `Int32` offset table followed by a
    contiguous UTF-8 byte blob, validated in O(1) by `QueryStoreFormat.openFrame` with zero scan over the name blob and zero
    `nameStarts` array allocation.
  - Replaced `NameTableReader`'s eager `count`-element `decoded` and per-`QueryNames` `resolved` arrays with two-level on-demand
    256-entry page tables backed by zero-copy offset reads directly from the mapped segment `Bytes`.

## Consequences

- An idle server exit, a crash and a one-shot build all start from the last build's results instead of from sources.
- Every kind carries a persistence policy and, for Value, a codec: more to maintain, offset by deriving codecs from one
  declaration.
- Process-local ids cannot leak into the store by construction.
- Every build pays for full read recording (2.3% today) and for writing the store.
- The floor of a one-shot build stays at VM start-up, about 1 s of JIT, until lazy JIT or an ahead-of-time compiler.
