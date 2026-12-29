# Compile-server memory: keep what decides, recompute the rest

Status: proposed; measured again (below), steps 1 to 3 built and step 4 in part, the IR and HashLink bodies it keeps packed
("As built", at the end). The order of what is left is in [COMPILER_FOUNDATIONS.md](COMPILER_FOUNDATIONS.md), gap 3.

## Where the live data is

When this note was proposed, the live UI session (perf-guard `--only=live --live-owners`) held 461 MB of live blocks at the last
edit's `write-done`; live pruning (MODULE_SECTIONS.md, "As built in slice 4c") took that to 369 MB. The census is now taken at
`request-done` (step 1), once the build's result and its response are gone: 359.9 MB. The build itself held only 9 MB the
session does not keep, as the final IR its result carries is the inline cache's too (`IrInlineCache.published`).

By first retention path at the last edit's `request-done`. The paths are breadth-first, so a block several owners hold is charged
to the one nearest the roots:

| Path | MB | What it is |
|---|---|---|
| `SessionState.modules` | 68.8 | typed functions 23.6, token tables 17.8, ASTs 11.9, declaration state |
| `SessionState.inlineCache` | 48.2 | the final IR (`IrInlineCache.published`), which the lowered functions and the assembler also name |
| `SessionState.queries` | 39.3 | IR memos by kind 22.1, the walk memo 15.4 |
| `SessionState.irGeneration` | 36.0 | IR generation's memo per function |
| `SessionState.semanticProgram` | 34.9 | signatures 17.6, the declaration index 9.8, lifecycle 2.7 |
| `CompilerPublication` | 24.4 | the acknowledged publications' snapshots and ABIs |
| `CompilerSession.encodedModule` | 23.8 | the written module's `HlCode`: functions 15.5, relocations 5.2 |
| `SessionState.stageMemos` | 20.4 | stage facts 10.6, contributions 3.7, inline queries 3.7 |
| `SessionState.backend` | 12.7 | the assembler (published functions, section memo, symbol tables) |
| `SessionState.declarationFacts` | 10.6 | |
| `Compiler.ffi` | 6.2 | the FFI interface models (`HxiInterface`, documentation 2.0) |
| `SessionState.purity` | 4.5 | |
| the rest | 30 | the last typed program, types, the published ABI, type mentions, the function map, globals |

First paths overstate what an owner keeps alone. Released one at a time at the last edit's `request-done`, with a census after
each (a local diagnostic, not committed), what each kept alone:

| Released | MB alone | |
|---|---|---|
| `CompilerSession.encodedModule` | 0.0 | its `HlCode` is the cached compile result's too |
| `Compiler.cachedCompileResult` (then) | 1.0 | the module's own tables; its functions, relocations and IR are the assembler's and the inline cache's |
| the publications' assemblers' function caches (`HlFunctionCache`) | 11.9 | |
| their section memos, published entries and maps | 2.3 | |
| their type registries | 1.4 | |
| their objects, inline caches, reachability, owners, backend rest | 1.3 | |
| their typed and semantic programs and published ABIs | 1.9 | |
| their modules | 2.5 | the edited module's old states and each snapshot's module map |
| the publications' ABIs | 3.0 | |
| the rest of the publications | 0.1 | |

So step 2 as written frees about 1 MB, not 34: the module's object graph is the published functions the next build reuses.
Step 3's share is 24.4 MB, of which the function caches are half.

### By source package

The UI session's live data split by the package of the source each part comes from. The census has no source, so this is an
attribution by proxy: per module, its tokens, typed functions and IR instructions, and per function of the final IR, its
instructions (a local diagnostic over `SessionState.modules` and the final program). The frontend's module state (tokens, ASTs,
declaration state) is split by tokens, typed functions by IR instructions, declarations (semantic program, facts, purity,
types, ABI) by typed functions, the per-function IR and backend state (inline cache, IR generation, stage memos, query memos,
backend, module) by final-IR instructions, publications by final functions, and the FFI models go to NativeKit.

| Package | Modules | Source | Tokens | Typed functions | Final functions | MB (approx.) | Of 359.9 MB |
|---|---|---|---|---|---|---|---|
| haxeon-ui (`packages/ui`) | 210 | 2.0 MB | 244 k | 3,032 | 2,408 | 176 | 49% |
| NativeKit bindings (`NativeKit.hx` and the other generated binding modules) | 14 | 2.35 MB | 245 k | 2,330 | 660 | 59 | 16% |
| standard library | 80 | 0.23 MB | 34 k | 641 | 748 | 42 | 12% |
| generated functions with no module (structure printers, runtime helpers) | — | — | — | — | 1,103 | 38 | 11% |
| platform, editor, gpu packages | 91 | 0.29 MB | 31 k | 399 | 379 | 22 | 6% |
| the app (user code) | 1 | 4 KB | 0.7 k | 23 | 22 | 1 | 0.2% |

About 21 MB (the function map, globals, the session's own records) is not attributed. NativeKit's bindings are as many tokens
as all of haxeon-ui and reach few functions: their 59 MB are frontend state (tokens, ASTs, declarations) for code the program
mostly does not run, which step 4's token-table and syntax eviction and a lighter binding form address.

## How comparable systems handle this

rustc's incremental mode serializes its dependency graph and query results to disk between runs and loads them lazily: the
disk is its cache because it is a one-shot process. rust-analyzer (salsa) keeps results in memory, evicts syntax trees and
some query results under LRU limits and recomputes them on demand, and marks library inputs as rarely changing so they are
barely revalidated. Roslyn holds syntax trees and text so they can be recovered: weakly referenced, spilled to memory-mapped
temporary storage, re-parsed when gone. gopls keeps compact per-package summaries and drops function bodies it does not need.
Sorbet keeps everything in memory but compactly (interned ids, flat arenas). The common rule: keep what decides whether
something changed, and the final outputs; drop large intermediate forms and recompute them; use disk mainly to survive
restarts.

## The rule here

The server keeps, per unit, what deciding reuse needs (inputs, digests, recorded reads) and the final output in its most
compact form. A larger form it can recompute from those is a cache the engine may drop: recomputing it gives the same value,
which warm-equals-cold already checks.

## Steps, in order

1. **Measure what is retained, not what a build holds.** Take the gated census after the build's result is released (or
   attribute the build's own working set separately), so the metric and each step below measure memory kept between edits.
2. **Final outputs as bytes.** `encodedModule` keeps the written module's `HlCode` graph (34 MB); patches need the section
   bytes and the lowered form only of functions being replaced. Keep the bytes; rebuild a function's object form on demand.
   `HlFunction`s held for unchanged functions go the same way.
3. **Publications share, not copy.** The acknowledged publications and the pending one (46 MB) hold state the current session
   also holds; as with the symbol tables' strings and globals, they keep a view or a difference, not their own copies.
4. **Recomputable intermediates are evictable.** The final IR of a function whose lowered output is kept (77 MB), its typed
   body once its IR is kept (24 MB), a module's token table after parsing (18 MB): each is dropped after the build that made
   it, or under an LRU bound, and recomputed when a later edit needs it. The engine knows which memos read which, so dropping
   a value keeps its digest and reads; a reader that finds it gone recomputes it. The edit replay and `--check-reuse` cover a
   recomputed value equal to the dropped one; the stage benchmark and perf-guard cover the cost of recomputing.
   **Package code is a tier of its own.** In the UI session about 99% of the live data is package code (the UI library 49%,
   NativeKit's bindings 16%, stdlib 12%, generated functions 11%, platform/editor/gpu 6%), the app's own code about 1 MB. A
   package's sources change rarely, so the server keeps for them only what other code and the output need: declarations and
   signatures (to type the code that uses them), final section bytes, digests (to notice a change) and the small inlinable
   forms the inliner reads; their tokens, ASTs, typed bodies and intermediate IR are evicted after the build that made them.
   Unreached package declarations keep their declaration, not their front-end state: NativeKit's 14 binding modules have as
   many tokens as the whole UI library but reach 660 functions. A package is validated by its files' digests once per build,
   as rust-analyzer's durable inputs are. An edit to a package file still hot-reloads: that package's intermediates are
   recomputed, so the first patch after it is slower, and warm-equals-cold covers that the recomputed values are the ones
   evicted. The tier is the eviction policy, not a second mode: the user's own sources keep everything, as now. Which roots are
   packages comes from the project's package roots (`PackageSourceRoot`), the stdlib included.
5. **Narrow columns.** The pointer-free blocks are the largest type in the census (188 MB of the 461 at `write-done` before
   slice 4c): the IR body rows, HashLink opcode arrays and token tables store every value as 32 bits. Per column, a value range
   that fits gets 8 or 16 bits (opcode kinds and flags, register and local indices), yes/no columns become bitsets, positions
   deltas, with a wide form for the function that needs it. Bool fields in objects are not worth packing: objects are 20–36
   bytes and the collector rounds an allocation to its size class. First measure each large column's value range and what it
   keeps alone; build only the columns where the narrow form saves. Also here: positions as a column of the body's rows instead
   of a `Located` object per instruction and terminator (475k objects), and interning repeated strings, spans and provenance.
6. **Disk, for restarts only.** Persisting the engine's state across server restarts (rustc's model) is a separate feature
   with a format of its own; restarts are rare next to edits. Not planned now. Package section bytes cached on disk by content
   digest, shared across projects and restarts, is where disk pays first, once the package tier exists.

Spilling live objects to disk to save memory is not planned: reading a function's IR back costs about what recomputing it
does (about a millisecond), and the large stable data (section bytes) is already compact after step 2.

## Expected

From the table: steps 2 and 3 about 50–70 MB, step 4 about 100–120 MB, so the UI session from 461 MB to roughly 280–320 MB,
and the compiler's own session by a similar share. Estimates; each step is measured with the census gate and must keep every
edit as fast (`perf-guard --only=incremental`, `--only=live` edit times).

Built, steps 2 and 3 took 15 MB (377.4 → 362.4 MB at `request-done`), not 50–70: the first-path figures they were estimated from
charge shared blocks to the owner nearest the roots. Step 4's figures above are first paths too, at `write-done`; what each
intermediate keeps alone is to be measured the same way before it is built.

## Open questions

- Step 4's policy: drop after every build (simplest, a body edit then recomputes the few functions the inliner reads from
  callers), or an LRU bound (keeps recent ones, a knob to tune). Measure the first; add the bound only if edits slow down. Built
  the first; no edit slowed down ("As built", step 4).
- Whether step 1 changes the gate's baseline enough to re-record it: yes, by 9 MB, re-recorded with the reason.
- Order of the package tier and the narrow columns: the tier first, since it removes most of what narrowing would shrink;
  narrow what is left, measured after the tier.

## As built

### Step 1: the census measures what is kept between edits

The compile server marks `request-done` once a compile's response is out and its result released, before the collection
between requests (`CompilerServer`), and perf-guard's live census is taken there (`measure_live_growth`), so the gated live data
is what the session keeps from one edit to the next. The incremental part's census stays at `write-done`: its builds are read
from the server's log as each response arrives, before the server has settled. The baselines moved with the measure, not with
the compiler: the UI session 386.40 → 377.38 MB and the small project 9.33 → 9.12 MB (perf-guard's bytes; 359.9 and 8.7 MB in
the census's MiB).

### Step 2: the session keeps the written module as bytes

`CompilerSession` kept the bytes it wrote and their build id, keyed by the bytes object (a reused build's artifact carries the
same one), not the module's `HlCode` (it keeps neither now: the artifact carries its build id, the digest of the sections'
directory, `HlSectionOutput.buildId`); and a compiler that tracks publications keeps no compile result (`Compiler.rememberCompile`),
since none of its builds is ever answered from one. So between edits a live session holds the module's sections and no object
graph of it: the UI session 377.38 → 376.33 MB, the small project 9.12 → 9.02 MB. Far less than the 34 MB the first-path table
suggested, as the module's functions and relocations are the published functions the next build reuses
(`HlModuleAssembler.published`, the section memo).

Nothing is rebuilt on demand, as nothing between builds asks for the object form. A plain session still holds the last module
through its reuse snapshot (`PipelineSnapshot`) and cached result, which hand it back for a build of the same inputs. The
published `HlFunction`s stay objects: every build's module is made of them, and the section memo keeps a section while its
functions are the same objects (`HlSectionWriter.unchanged`); holding them as bytes would mean writing kept sections without
their functions, which step 4's eviction can take up.

### Step 3: publications share what the current state holds

Each publication kept to take back holds the state its build started from (`PendingPublication.snapshot`), a whole
`SessionState` the compiler returns to on a refusal or a retraction. Copies share what a build does not change; what they did
not share, at the last edit (released one part at a time, as above): 24.4 MB over the three acknowledged publications.

- **The rewritten functions.** Half of it was each state's own copy of about 260 functions: those whose runtime calls go through
  a shared helper (`IrSharedRuntimeCalls`), rewritten afresh by every live build, as only a plain build gave the rewrite its
  memo. A live build now keeps it with the published functions (`HlModuleAssembler.published`), so a function that is the same
  object keeps the form the last build gave it, and every state holds the same one: publications 24.4 → 14.1 MB, the UI
  session 376.33 → 365.95 MB.
- **The ABI descriptions and the type registry.** Each build described its runtime ABI afresh, and each state copied the type
  registry's tables. A description now takes the previous one's table wherever it has the same entries
  (`RuntimeAbi.describe`, `previous`), so a body edit's description is the last one's but for what moved; and the registry's
  copies share their tables until one changes, a compatible redeclaration keeping the registered descriptor
  (`TypeRegistry.copy`, `declareClass`): the UI session 365.95 → 362.39 MB.
- **What is left** (10.1 MB over the three publications, released one part at a time): the edited modules' old states 2.5
  (a body edit of the app's one file writes about 40 modules, `Main` and 39 of haxeon-ui and the platform package, not traced
  yet, and each written module is a copy with its own tables); the typed and semantic programs 1.9; the
  function cache's tables 1.2, the section memo 1.2 and the published entries' map 1.0, each a map over every function or
  section that a build copies once it changes one entry; types, objects, reachability, owners and the inline cache's own maps
  about 2. These are the history a refusal returns to, plus whole-table copies of small changes; a table that keeps each
  entry's history, as the query database's rollback log does, would make them differences, and is the next cut if they grow.

### Step 4: package code keeps less

What each intermediate keeps alone, released one at a time at the last edit's `request-done` of the UI session (a local
diagnostic, as for step 0; every module, of which the app's own is one): the token tables 14.7 MB, the modules' syntax trees
10.1 (their canonical declarations 0.9 more), the stage memos 27.6, of them the walks and contribution summaries 16.2, the
per-stage function memos 9.5, the inliner's memo 0.9 and the stage facts 0.5; the typed functions with the last typed program's
list 6.1; the generated IR and its memo 0.9; the final IR the inline cache holds 0.1, as the stage memos and the assembler hold
the same functions. So the 77 MB of final IR the first paths charged to the inline cache are not the inline cache's: what is
kept alone is the frontend's state and the stage memos' intermediate forms, about 40 MB, not 100–120.

**The tier.** A module is package code (`ModuleState.packageCode`) when it is the standard library's, a dependency's, or an
FFI module projected from an interface (which a session never changes). The project's dependencies are named by the CLI:
`CompilerInputs.dependencyRoots`, every source root of a package other than the root package and the FFI projections of their
imports, which `CompilerProvider` passes as `--dependency-root=`. Most packages do not scope their roots (`scopeSourceRoots`),
so `PackageSourceRoot` alone does not tell them apart from the project's own roots; a request without the flag keeps
everything, as before. The tier decides what is kept, never what is built.

- **Tokens.** A module of package code keeps no token table after its parse in a session without semantic models
  (`ModuleAnalyzer.parse`): nothing in the compile server reads it again, and an edit of the file parses it anew. A semantic
  model made later lexes the file again (`ModuleState.keptTokens`). The UI session 362.70 → 344.35 MB, the small project
  9.02 → 8.60 MB (the standard library's tokens).
- **Typed bodies.** A function a build types and lowers to IR lets go of its typed body once the build's IR is assembled
  (`FrontendCompilation.releaseTypedBodies`), in place, so every holder (the module, the last typed program, a class's
  methods, the publications' snapshots) lets go of it; what the body reached stays on the function
  (`TypedFunction.releasedReaches`) for the sweep of unreached bodies. Nothing reads a typed body once its function has IR: a
  later build keeps the IR until the function is typed again, and typing it again (an edit of its file, or a read that
  changed) makes a new body from the canonical declaration. A helper a build takes as it is (`TypingSession.keptHelper`) is
  published with the IR the database holds under its name, wherever it is published. At first only package code let go
  (the UI session 344.25 → 322.96 MB, the small project 8.60 → 8.07 MB) and helpers kept their bodies; every function now does,
  which a restart from the query store relies on (ADR 0025 step 4): the self-compile session 1000.4 → 893.4 MB, the UI
  session 322.8 → 320.9 MB. `--check-reuse` covers it as it covers every kept result: the frontend and the live build run
  afresh must give the same IR (`checkFrontendReuse`, `checkLiveAfresh`), which a build that read a released body would not.
  A session that indexes semantics (the language server) keeps its bodies, which the index reads.
- **Policy.** Both are dropped after the build that made them, with no bound: no edit got slower, so no LRU bound was added.
- **What is left**, released one part at a time as above (the syntax trees of package code, after the token change; the rest
  over the whole program):
  - *Syntax trees* 10.2 MB, of which the function bodies 5.6. With the typer-state pieces 1, 2 and 5 built (TYPER_STATE.md), no
    typer state reads a tree; the frontend still does, every build: the module graph parses again any module of the reused
    reachability whose tree is gone (`FrontendCompilation`, `parseReached`), and the names every module sees are kept by the parse
    object they were made from (`ModuleNames.madeFrom`); and when they are remade, the static-extension table, the initialization
    order, a module's resolution after a module came or went, and every module's canonicalization after the alias universe moves.
    The first two need a module's summary that outlives its tree before the tree can go.
    The bodies are read only to make the canonical declarations again, which a change of the names every module resolves
    against (a type added anywhere) does for every module: dropping them means parsing every package file again on such an
    edit, a latency cost on an edit of the app's own code, for 1.6% of the session. Not built; it pairs with making the
    canonical declarations independent of that universe.
  - *The IR stages' intermediate forms* 9.3 MB: what each per-function stage but the last made of each function. The stage
    driver runs each stage over the whole program and verifies a memo by the version of the function it is given, so a stage
    whose memo misses needs the object the stage before it made; dropping those means recomputing a function's earlier stages
    on demand inside a later stage's run, which the driver cannot do yet (the passes prepare whole-program state per run).
  - *The walks and contribution summaries* 16.2 MB: what decides whether a walk is reused, kept by the rule; narrower forms are
    step 5's.
  - *The final IR the inline cache holds* 0.1, *the generated IR and its memo* 0.9, *the canonical declarations* 0.9 and *the
    inliner's memo* 0.9: not worth a mechanism each.

### Step 5: narrow columns, measured first

What the pointer-free arrays hold, from a census that also reads each `Int` array's values (a local diagnostic, not committed):
per owner field, the bytes, the length against the capacity, the value range, and what the array would take at the narrowest
width its values fit (8, 16 or 32 bits, per array, so a wide function keeps its width), and the bytes of blocks whose content
another block of the same type repeats. At the last edit's `request-done` on the UI session (346.0 MB live):

| | MB |
|---|---|
| `Int` arrays, header and storage | 83.8 |
| the same at their exact length | 64.0 |
| the same at the narrowest width per array | 38.2 |
| of the 83.8, `IrBody`'s columns | 44.6 (32.5 exact, 19.2 narrow) |
| `TokenTable`'s columns | 10.1 (6.7 exact, 3.8 narrow; step 4 drops the packages') |

- **Capacity, not width, was the first cut.** An array made at a size (`copy`, `map`, `concat`, a column a builder copies at
  its length) got half its size again as headroom from the runtime (`hl_alloc_array`), though most are never grown: a frozen
  body's columns never are. It now gets the size asked for (at least 4), and growth keeps adding half (`hl_array_reserve`).
  The UI session 346.0 → 323.5 MB at `request-done` (perf-guard 362.70 → 339.21 MB), the small project 9.02 → 8.60 MB, the
  compiler's own session (the incremental part) 792.7 → 705.8 MB; a compile's output is byte-identical.
- **Width is the next 13 MB of `IrBody`, and needs a storage it cannot use yet.** Every row and value column fits 16 bits in
  all but a handful of functions (rows to 3,941, operands to 4,810, values to 3,440, opcodes to 71), so 8 or 16 bits per body
  would halve them. But the language has no narrow integer storage the compiler's own code can read at array speed: `Bytes`
  reads 16 bits as two checked byte reads, and the compiler builds with stock Haxe too. A typed narrow array (a value array of
  `UInt8`/`UInt16` lowered to `MemoryLoad` of that size) comes first; then the frozen body's columns move to it at `freeze`,
  where nothing edits them again.
- **Headers are as large as the data in small bodies.** A body has 26 columns, each an array header and a storage block
  (about 50 bytes before any element), and a median body has a few dozen rows: per body, about 1.3 KB of the columns is
  headers. Packing a frozen body's row columns into one block is the larger cut than width alone, with the same prerequisite.
- **Duplicates are spread thin.** Equal blocks of the same type add up (equal `Int` arrays 35 MB, mostly short and empty
  columns; equal strings 7.7 MB), but no owner holds more than 2 MB of repeated strings, and whole bodies are not repeated:
  equal columns are different functions' equal shapes (a straight-line body's links). Interning would need a table for each.

### Step 4, continued: kept function bodies are packed between builds

Measured on the compiler's own session (perf-guard `--only=incremental`: a cold build, body edits, then a signature edit of a
widely used function and two more body edits). Figures in MB are the guard's; figures in MiB are a census after each build of
the same session with one IR thread. What a body edit reads of the
functions it does not change is next to nothing, so a body the session keeps for a later edit is held packed and decoded when
that edit comes.

- **HashLink function bodies.** A lowered function holds its body packed (LZ4) once the build's sections are written
  (`HlFunction.pack`, `HlModuleAssembler.wroteSections`); the section writer unpacks the functions of a section it encodes again.
  Live data after body edits 823.7 → 805.7 MB. A body edit asks 16,151 functions to pack, of which all but its own already
  are, and decodes 9; the loop is 0.1% of it. The line and call edits cost 0.6% more and a new method 1%: the blocks packing
  frees leave holes that later allocation fills more slowly.
- **The IR stages' forms.** A form a per-function stage made is held packed (`IrPackedBody`, an `IrBodySource` beside the query
  store's): its rows and values written as differences from the ones before, then LZ4, sharing the pools of the body it came from.
  A read decodes a new body and keeps nothing, so readers on several threads share no state; a stage about to hand a packed body
  to its workers holds it decoded once (`IrStageMemos.unpack`) until the next pack. The stages note the forms they make
  (`IrStageMemos.kept`), so packing walks no memo table. The server packs after the requester has its answer
  (`CompilerSession.betweenBuilds`), before the collection between requests; a host that does not call it packs at the start of
  its next build. Only one thread at a time changes how a function holds its body, while no other reads functions: the build's
  thread before it starts a stage's workers, or the thread packing between builds once the compile thread is joined.
  Of the kept forms, 120 MB raw are the stages' intermediate ones, 46.0 the ones the program ends with and 39.7 the generated
  ones; differences and LZ4 keep 47% of a sample and about 57% in the session (LZ4 alone 59%, its slower levels 40% at a cost
  that does not pay). Live data after body edits 776.0 → 746.5 MiB, after the later edits 809.9 → 776.3. A signature edit costs
  1.3% more (the inliner decodes about 7,600 of its sources); the other edits and a cold build are within 0.1%. Packing takes
  274 ms after a cold build (10,939 forms), 123 ms after the signature edit (2,636) and 0.4 ms after a body edit; a request that
  arrives meanwhile waits, as it does for the collection.
- **Every stage packs the forms of its own kind.** At first only the stages from the type creation scan to the last one
  before the inliner did: packing the rest freed 14.7 MiB more (`IrBody`'s columns 209 → 177 MB) and left the body, line, call
  and signature edits where they were, but cost a new method 7.7% and a new closure 6.4%. One step was the whole of that: the
  type creation scan (`IrUninstantiatedTypeNulls`) kept what it read by position in the function list, so an edit that
  changed the list read every reached function's body again, 4,325 of them packed forms. It now keeps what the reached
  functions create as a contribution summary and reads the class tables of the program's index, which costs those edits 4 to
  5% less by itself, and with it packing every stage is free: new method, closure, class and parameter edits measure the same
  with and without. The list of stages that pack is gone. Live data after the cold build 777.1 → 763.3 MB, after the later
  edits 799.7 → 785.2.
- **The forms the program ends with** are packed too where the backend lowers again only what a build changed
  (`BackendSession.readsEveryFunction`, false for HashLink, whose lowering keeps what it made of each function): 6,089 forms
  more after the cold build, 12.9 MiB less live (733.4 → 720.5 after body edits, 752.1 → 739.2 after the later edits). With
  them packed an edit to the compiler's sources decodes 0 forms for a new method, 2 for an added call, 10 for a body, about
  220 for a new closure, class or parameter, and about 5,000 more for the signature edit, which measures 0.2 to 0.5% slower;
  the other edits measure the same within the noise of two runs each. The WebAssembly and C backends read every function of
  the program on each build (`WasmModuleSupport.collectProgramUsage`, `stringifiableEnums`, `nullaryEnumKeys`,
  `reachableCNatives`, and their lowering, which keeps nothing by the function), so their sessions keep these forms decoded.
  They can pack them once those scans read a per-function summary kept with the function, as the reachability walks read
  `IrEdges` and the type creation scan reads its summary. Counted by noting the callers of `IrPackedBody.body` in a local
  build.
- **What stays decoded** is the generated functions (52 MB), kept by the kinds the stages share and read whole by the
  frontend's call and type scans when the set of functions changes: packing them as well frees 4 MiB more and takes a body
  edit from 10 decodes to 45 and the signature edit to three times as many.
- **Functions of earlier builds.** Kept lists that a step refreshed only when it ran in full held the functions of the last
  build it did: the type descriptors' filters, the dispatch walk's cache, the contribution summaries and the walk of what the
  functions need of the runtime. Each now keeps keys and versions, or is settled when its step's cache answers. After the
  signature edit and two body edits the first two took the session 874.3 → 861.4 MB, and the last two 809.9 → 797.8 MiB, which
  is what a fresh server compiling the edited program holds (798.0). The last two held the same 1,300 functions, so releasing
  either alone freed nothing, and the census names only the nearest owner: found by dropping groups of the session's stores at
  one build in a local build and counting `IrFunction` objects after it. The guard keeps the figure (`late_server_live_bytes`).
- **Syntax trees, held packed.** The bodies a session keeps after its first build are 19.3 MB of kinds and ints in 38,300
  slabs and 5.7 MB of source positions (an earlier figure here, 35.5 MB, counted the positions a parse and its canonical copy
  share twice). Builds after the first read few of them: 32 in a body edit, 91 in a new call or closure, 209 in a new method,
  1,550 in a signature edit and 3,792 in a new class, where the purity walk reads 3,646.
  - *The demand scan reads a body once.* The walk scanned again every body that was to be typed again, though the body was the
    one last scanned: 1,329 of the bodies a signature edit read. A scan is stamped with the revision of the declaration facts
    it was made at, and the walk follows it while the function's body and signature facts have not changed since
    (`DemandedBodies.keptScan`); a build that checks its reuse scans again and compares. The signature edit costs 1.1% less.
  - *A packed body unpacks itself.* Between builds the session holds each slab of 256 bytes or more LZ4-compressed and
    frees it (`AstBody.pack`, from `SessionState.packBodies`). The nine readers of the columns find the slab null and unpack
    it (`AstBody.columns`), on whichever thread reads first. Restoring before the phases that run on workers was not an
    option: in a signature edit the typer itself runs on them, and 1,347 of the bodies it reads are read there, among them
    other functions' bodies (a generic's, an abstract's constructor) no list names beforehand.
  - *The fence.* Threads that read a packed body at once unpack it one at a time under a lock, but a reader that finds the
    slab takes none, and a processor that orders its stores loosely (ARM64) may show another thread the pointer before the
    bytes it points to. The runtime gives compiled code a fence for that now (`runtime.memory.MemoryFence`, the VM's
    `memory_fence`): the block is filled, then the fence, then the store that shows it.
  - *Measured.* The 11,900 slabs large enough to pack are 17.7 MB and pack to 9.6 MB, in 85 ms after the first build and
    5 ms after a later one, most of that the walk over every body. A signature edit unpacks 1,132 bodies (3.0 MB) in 10 to
    14 ms, a new class 1,329 in 5, a body edit 19. What the session's live figure and the edits' instruction counts are
    with it is not measured yet.
  - *Byte planes, not taken.* Laying the ints out by byte plane before LZ4 packs the same slabs to 5.6 MB, 4 MB less. The
    loops that lay them out and back are compiled code, not the library's: the first pack is no slower, a signature edit
    unpacks in 14 to 21 ms, but in a compiler built for development, as the tests' is, they are slow enough to make the
    edit catalogue a third longer (220 s for 166). A call of the runtime's would give the 4 MB without that.
  - *Left.* The source positions (5.7 MB; a parse and its canonical copy share a block, so a packed form has to be shared
    too), and letting a typed body go altogether, parsed again by body when its function is typed again, which would free
    what the packed forms still take.

With this the session's live data after body edits is 749.7 MB (the guard's recorded figure before it: 823.0) and 771.8 MB after
the later edits (872.8).

### Step 6: packed bodies leave memory while a server waits

A kind released on its own showed where the live data was (self-compile, 841 MiB after two body edits): typed bodies 0.3 MiB, as a build
already drops them; syntax 23.5; the IR stages' memos 208.8, of them about 108 MiB of packed bodies with their names. The bodies are in the
query store too, which a server writes at its first pause (10 s, `HAXEON_COMPILER_PAUSE_SECONDS`).

- **At the pause, the session reads its IR bodies from the segment it just wrote** (`CompilerSession.saveAndEvictDeferred`,
  `IrFunctionTable.evict`). The segment is mapped, its pages are given back to the system, and a function holds only where its body lies.
  A read decodes the body and keeps nothing, as a packed one's does. The next segment does not write such a body again; a store written
  whole reads them all once and moves them to the new segment.
- **All holders of a body move together.** Forms packed together share their bytes, so the inliner's forms are replaced as well.
- **The table of names and positions stays small.** This process gave the ids, so it keeps them by index and only the strings of the
  written table: reading the table back took 34 MB, more than a third of the gain.
- **A form is numbered without decoding it**, so a body the inliner and a function both hold is written once: 19,800 of 147,500 bodies
  fewer, and a first segment 12 MB smaller.
- A segment that cannot be mapped leaves the bodies packed. A server that is never idle, or keeps no store, gains nothing.

| self-compile, after a pause | before | after |
| --- | --- | --- |
| live, first build | 837 MB | 740 MB |
| live, four body edits later | 844 MB | 748 MB |
| live, after a signature and a body edit | 857 MB | 766 MB |
| resident, first build | 1,088 MB | 977 MB |

(Census MB, of 2^20 bytes.) The output is byte for byte the same. A signature edit from evicted bodies allocates 2.21 GB against 1.80, as
each decode reads the store's form; its wall time and a body edit's are within the noise of the runs. The guard keeps the figure
(`idle_server_live_bytes`).

Syntax is not evicted: it is the smaller part, and `AOT_SERVER_AND_EVICTION.md` has why a type added anywhere reads it all again. (Step 7
moves its packed blocks without reading them again.)

### Step 7: blocks without pointers leave the heap while a server waits

At the pause (743 MB live) no table stood out: the session's objects are many and small, but about 200 MB of the heap was blocks that hold no
pointers, which the heap gains nothing by holding: columns of integers, packed syntax and lowered bodies, the written module's sections,
source texts.

- **They move to mapped files that are read and written in place** (`ColdArena`, `StoreNatives.scratch`), in the query store's directory,
  with no name, so that they go with the process. The next build finds each where it lies and may write there, so nothing is read back,
  decoded or allocated for it, unlike a body evicted to the store. The system can take the pages back; those of a heap it can only swap.
- **What packs already moves them.** `CompilerSession.packCold` goes through what `betweenBuilds` packs (`NarrowColumn.narrow`,
  `AstBody.pack`, `HlFunction.pack`), and through the tables of names, positions, prints and first givers. A column that outgrows its
  block goes back to the heap until the next pause.
- **A chunk lives as long as something in it**: a column or `Bytes` holds its chunk as it does another's memory, and the collector unmaps it.
  A `String` has no word for that, so texts move to chunks that stay, 64 MB at most; past that texts stay in the heap. A partial view of a
  `Bytes` or text that moves would read freed memory: none is kept of what moves in place, and what may have one is copied (`copied`).
- **Tables became flat first**: names by one integer per slot (`NameIndex`, for symbols and facts, instead of `Map<String, Int>`), first givers
  (`IrEdgeGivers`), a source's lines and declarations, prints and digest numbers as `IntColumn`.
- On Windows, or where the file cannot be made, all of it stays in the heap. The files take disk while the server runs, as much as they hold.

| self-compile, after a pause | before | after |
| --- | --- | --- |
| live, first build | 743 MB | 545 MB |
| live, four body edits later | 751 MB | 551 MB |
| live, after a signature and a body edit | 770 MB | 559 MB |
| resident, first build | 987 MB | 774 to 782 MB |

The output is byte for byte the same after every step. A no-op allocates what it did, and a body edit and a signature edit within 1%.

What is left is objects with pointers, none above 11 MB: IR functions and values, field stores, syntax nodes, maps by name. Less than this
takes fewer objects, or references half as wide.

### Step 8: fewer objects in the three most numerous kinds that could give them up

Step 7 left objects with pointers. A census after a self-compile's first pause (546.6 MiB live in 8.27 million blocks) has no
large kind among them: the compiler objects with the most blocks were argument values (`IrValue`, 157,710), stored bodies'
handles (`IrEvictedBody`, 126,585), functions (119,060), walk edges (`IrEdges`, 97,663) and symbol requests
(`HlSymbolRequest`, 96,643), none above 11 MB.

- **Argument values are shared** (`IrSharedValues`). Each form of a function kept by a stage, a walk or the backend had its own
  `IrValue` per argument, equal to the other forms' and, for receivers and common parameters, to other functions'. At the pause,
  where the session already goes through every stored function (`IrFunctionTable.evict`), equal ones (id, name and type) become
  one. 157,710 → 24,840. No build does anything more for it; a session that never pauses keeps them apart.
- **Walk edges are their list** (`IrEdges`, an abstract over `Array<Int>`). The object held the list and two fields used only
  while the list was read, which are now `IrEdgeReader`'s. 97,663 objects fewer after every build, not only after a pause.
- **Purity dependencies are arrays** (`PurityDependencyEntry.dependencies`). Each node kept the walk's set, a map of several
  blocks; it keeps the names, in the order met.

| self-compile, one run each, same frozen input | before | after |
| --- | --- | --- |
| blocks live after the first pause | 8,267,027 | 7,987,611 |
| live, first build, after a pause | 546.6 MiB | 535.6 MiB |
| live, four body edits later | 552.6 MiB | 541.7 MiB |
| live, after a signature and a body edit | 566.2 MiB | 555.1 MiB |
| resident, first build | 788.4 MiB | 773.9 MiB |
| resident, four body edits later | 792.8 MiB | 776.7 MiB |
| resident, after a signature and a body edit | 819.9 MiB | 806.3 MiB |
| cold build allocates | 5,881.8 MB | 5,876.7 MB |
| no-op allocates | 1.2 MB | 1.2 MB |
| body edit allocates (the fourth) | 79.1 MB | 79.1 MB |
| signature edit allocates | 2,721.0 MB | 2,728.4 MB |
| body edit after it allocates | 104.3 MB | 104.2 MB |
| cold build wall | 11.48 s | 11.19 s |
| body edit wall (the fourth) | 0.16 s | 0.17 s |
| signature edit wall | 5.88 s | 5.80 s |

(Census MiB; allocations in millions of bytes. Walls were taken on a loaded machine and differ within its noise.) The server
built before and after writes the same bytes for a cold build, a body edit after a pause, a signature edit, a body edit after a
second pause, a restart from the query store and a body edit after it.

**Under 420 MiB was not reached, and this way does not reach it.** The three changes are 11 MiB of the 127 that would take.
What is left is spread thin: maps (the compiler's `HashMap`s alone own about 90 MiB of blocks, mostly small ones), 749,000
`Array<Int>` headers, and records with a handful of fields each. `IrEvictedBody` could give up its 4.8 MB only for an index in
every holder of a body and columns in its segment, about 2 MB net. The larger steps are dropping or packing whole tables while a
server waits, which the next edit pays for: the resolved declaration types (`DeclaredTypes`, about 15 MiB), the walk memos
(32 MiB) and what the backend keeps per function to lower it again (`HlFunctionQueries`, 47 MiB).
