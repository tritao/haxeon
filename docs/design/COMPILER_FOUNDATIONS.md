# Compiler foundations: what is left

Status: proposed 2026-12-24, for review; nothing here is started except where it says so. It replaces the plan of 2026-11-25,
whose items are done or folded in below ("What the earlier plans became"). This is the one plan for the incremental compiler:
the notes it links describe the parts, and [TODO.md](../../TODO.md) lists the next steps.

## What holds

These stay. The rest builds on them.

- **One database.** What a build keeps is a result in the session's query database with the reads it was made from
  ([QUERY_ENGINE.md](QUERY_ENGINE.md), [ADR 0025](../adr/0025-persisted-query-database.md)). Cold, warm, restarted and live
  builds run the same code.
- **A warm build gives what a fresh one gives.** `--check-reuse` and the edit replay check it
  ([WARM_REBUILD_REUSE.md](WARM_REBUILD_REUSE.md)).
- **Results belong to stable identities**, not to who asked first ([ADR 0042](../adr/0042-results-are-owned-by-stable-identity.md)).
- **Output is made of sections** the loader links, so a new function moves no index of another module
  ([MODULE_SECTIONS.md](MODULE_SECTIONS.md)).

For every kept result, three questions have separate answers: is it needed (reachable from this build's roots), is it current
(its reads hold), and did it change (a reader sees another value). Most reuse bugs so far answered one with another.

## The four gaps

| | Today | Goal |
|---|---|---|
| 1. Work follows the change | a body edit costs 2.5 times as much at 1,200 generated units as at 300 (220M and 89M instructions) | at most 1.25 times |
| 2. Dependencies as fine as the use | an edit of one member of a widely used class has a fixed cost of about 250 ms | users of other members do no work |
| 3. Memory has owners and limits | about 345 MB live for the UI app, without a rule for what is worth keeping | every store declared, one budget |
| 4. One set of reuse rules | what a unit is gets decided by its name in 16 files of the front end | one table, three ways to keep a result |

## 1. Work follows the change

**Problem.** A stage learns what changed by looking at the whole program. The IR stages already pass a list of changes on
(`IrStageChanges`), but 16 places in 9 files drop it: the entry prune, the inliner, the dispatch entries, the value array and
inline enum rewrites, the runtime surface and the stage driver's own cases. After each, the next stage compares every function.
The front end gives the first stage no list at all, and the backend gets names.

**Design.** A stage is a function from its input's change to its output's change:

```
stage(last output, change of the input) -> output, change of the output
```

- **`ProgramChange`** is the one value stages pass. For functions, and for each program table (objects, interfaces, enums,
  static fields, natives), it holds the entries added, changed, moved and removed since a named revision. It grows out of
  `IrStageChanges`; it does not sit beside it.
- **Entries are identities**, never positions. A new function then changes one entry. Order is decided once, where output is
  written.
- **Moved is not changed.** An entry at other lines and otherwise the same is moved. Only readers of positions look at it.
- **Unknown is a value.** A stage that cannot tell says unknown, and the next one compares everything, as today. So stages
  convert one at a time, and every unknown is counted and reported with the stage that said it.
- **Equal output ends the change.** A stage leaves out what it made again and found equal.
- **Whole-program questions take one of two forms:** a summary, which takes away an entry's old contribution and adds the
  new one (`QuerySummary`), or a walk that keeps the reason for each thing it reached
  ([REACHABILITY_REUSE.md](REACHABILITY_REUSE.md)). A step that fits neither says why where it is declared.

**Check mode** runs the stage with unknown and compares. A difference the change did not list is an error.

**What keeps it true.** Each stage counts the entries it visits. A test makes the same edit in programs of two sizes and
requires the same counts, which catches a new whole-program loop on any machine. `generated_body_edit_per_unit_instructions`
stays as the cost of it.

**Steps:**

1. Count visits per stage for a body, line, call, member and signature edit, and rank the stages. **Done:** see "What the
   counts say" below.
2. The front end states its change to the first IR stage, from what it retyped, dropped and moved.
3. Convert the places that drop the list, the most expensive first.
4. The backend takes the change in place of the regenerated names and the publication's scans.
5. The front end's own loops over modules, snapshots and publication, by the same ranking.
6. Delete each comparison with nothing left to find, and add the two-size test.

**Not decided:** each stage that rewrites copies the function list. A table that shares its unchanged part would end that, but
costs every read. Measure the copies in step 1 first.

### What the counts say

Every session counts, per IR stage, the functions it compared and copied (`IrStageVisits`; `--verbosity detailed` prints
them as `stage visits`). On the generated program at 1,200 units, about 19,000 functions, in a settled session:

| Edit | Compared | Copied | The change is lost after |
|---|---|---|---|
| body, line | 111,000 | 58,000 | nothing |
| member | 316,000 | 229,000 | nothing, but a new function moves places, which every stage takes as unknown |
| signature | 515,000 | 77,000 | 7 stages, the enum dispatch first |

A call edit, counted at 300 units, compares 1.7 times what a body edit does: the runtime surface and the inliner lose the
change. A body edit compares the whole list only in the two walks and four request summaries, and copies it whole for three
stages that make changes of their own (`nullable-scalar-flow`, `scalar-arguments`, `enum-tag-lowering`).

**The IR stages are no longer the largest part.** Of the instructions a body edit gains between 300 and 1,200 units (112M):

| Part | Share |
|---|---|
| typing phase (what is kept from last build, binding, demand) | 24% |
| backend session (section writing, lowering tables, source texts) | 21% |
| IR stages: 14% over the logical program, 3% over the lowered one | 17% |
| semantic assembly | 9% |
| declaration tables and published objects of the IR | 7% |
| pruning of the kept functions | 6% |
| the rest | 16% |

So steps 4 and 5 come before step 3 for body edits. Step 3 pays for member and signature edits.

The 3.5% rise was not one. The baseline had taken a cheaper edit at 300 units without the edit at 1,200, and the slope between
them kept its older value.

## 2. Dependencies as fine as the use

**Problem.** The front end's facts are nearly there: a signature, a field, an enum case and a class's header are read on their
own (`FactAspect`). Past it, code reads whole objects. Inserting a field makes about 1,000 functions again on the 1,000-unit
program though 13 are typed again; the inliner passes most of them on
([report](../reports/2026-12-insertion-regeneration.md)).

**Design.** A reader records what it used, and each of these is a fact of its own:

| Fact | Changes when | Read by |
|---|---|---|
| Header | kind, base, interfaces, type parameters | naming, holding, casting |
| One member | its type, access or flags; also when it appears or goes | typing a use of it |
| Representation | how a value of the type is held and passed | calls, generic code |
| Field place | the field's slot or offset | code that reads or writes it |
| Method entry | the method's slot in the class table | calls through the table |
| All members | any member is added, removed or renamed | code that lists them |

- **Code before layout names the member, not its place.** The place is read where code is laid out, so an insertion makes only
  the functions that use a moved place again.
- **A class table changes by entry.** It is compared member by member and publishes a change (gap 1) of the entries that differ.
- **A missing member is a read.** Code that looked for a name and did not find it depends on it staying absent.
- **The rule for `Members`:** only code that lists members reads it. Any other read of it is a gap to close.

**Steps:**

1. For a field added, a method added and a member's type changed on a widely used class, list each reader made again and the
   fact that caused it. Separate what is needed (a real layout change) from what is not.
2. Split the object facts of the IR stages and lowering as above.
3. Make the inliner's memos read those, not the object.
4. Narrow the front end's remaining reads of `Members` the list names.
5. Specialized classes: a member of a generic class makes only that member's specializations again. ADR 0042 does this for
   ordinary methods; extend it only where the list shows repeated work.

**Limit.** An edit that really changes a layout or an interface costs what its users cost. The goal is no work beyond that.

## 3. Memory has owners and limits

**Problem.** Savings so far came from finding one holder after another by census. Nothing says what a store is for, so nothing
decides between them, and growth shows only as a number that moved. The UI app's went from 299 to 345 MB with newer UI sources,
unexplained.

**Design.** Each kept kind declares its class, beside how it persists (ADR 0025, 4):

| Class | What it is | Rule |
|---|---|---|
| Decides | digests, reads, summaries | kept, as small as it can be |
| Output | sections, slots, the running module's state | kept packed |
| Can be made again | typed bodies, trees, tokens, the stages' forms | may go; making it again gives the same value |
| History | what a refused publication returns to | differences, not copies |

- **One owner.** Other holders name the entry by its identity. What an old revision needs is history's to hold.
- **One budget**, as bytes per function of the program, so a larger program is not a leak. Between requests the server adds up
  each kind's bytes. Over the budget, it lets go of what can be made again, the least recently used first.
- **The report is by kind,** in the same classes, so growth names its owner without a census.
- **Process-wide tables** (`IrSymbol`, `IrTypeIds`) only grow. Compact them between requests once they pass 1.5 times what the
  last build used: release the text and the lookup entry, and never give a released id to another name.

[SERVER_MEMORY.md](SERVER_MEMORY.md) has what was measured and built; its package tier and packing are the first cases of
these classes.

**Steps:**

1. Attribute the UI app's 46 MB by kind: new code, or a store that grew faster than the code.
2. Declare the class of every kind, and list what is kept outside the database. Each of those moves in or is named an exception.
3. Report bytes by kind between requests, and guard bytes per function.
4. Let go over the budget, only if step 3 shows a need. Latency comes first: an edit must not get slower.
5. Publications as differences, then the compaction.

## 4. One set of reuse rules

**Problem.** Each stage's reuse is tested, and the bugs came from where two meet. The last one is typical. `ProgramUnits` knew
functions and field initializers, but not inline constants, which are units too. So moving a line above a constant looked like a
lost function and marked the whole program again. No rule was wrong; one list was incomplete.

**Design.**

- **A unit has a kind.** One table states, for each kind (function, initializer, inline constant, constructor, specialized
  owner, shared helper, function made for one unit): how to tell it still exists, whether it is a root, who owns it, and what
  moving it means. A name's prefix is read in one place, where the name is made. A new kind does not compile until each
  question has an answer.
- **A result is kept in one of three ways:**
  1. *By its reads:* a computed or recorded result, current while each read holds.
  2. *By a reason:* a set reached from roots, kept while each reason stands.
  3. *By comparison:* a written value, replaced as a whole, whose readers see its changed entries.
- **Anything else is an exception with a name.** Two are known: the running module's slots and code, which are the state a
  patch applies to and not a cache, and the snapshot that answers a build without edits.
- **A hand-written list of reasons to start again goes away.** `ProgramUnits.lost` asks what happened to the units; that is the
  change of gap 1, by kind.

**Steps:**

1. Done: the table of unit kinds is `compiler.semantic.UnitKind`, which names the `switch` that answers each question.
   `GeneratedNames` still tells generic code from other code, which is not a question about a unit's kind.
2. Done: `UnitKindEditsMain` pairs every kind with every edit (moved, changed, added, removed, last user gone): the result equals
   a fresh build's, and only the expected work is done. It found that a line above a specialized generic class marked the program
   again, as one above an inline constant had. It also shows what is left for gap 1: code that names a new function, or stops
   naming one, still walks the demand and marks the units whole.
3. Done: audited every remaining reuse/memo/cache mechanism in `src/compiler/` and `src/compiler/driver/`, moved the remaining
   unmanaged stage and backend warm caches onto `QueryDatabase` (`WrittenQueryKind` / `IrWarmCache`), and documented every
   intentional exception with its owner, invalidation rule, and `SessionMemoryReport` accounting (see "Reuse audit and named
   exceptions" below).
4. Done (by exception): `ProgramUnits` (`SessionScope.units`, way 2) is the single authoritative post-typing liveness mark;
   pre-typing `ModuleFunctionEdges.stillCalled` / `stillCalledCached` stays as a conservative pre-typing retention filter whose
   per-module helper-call index lives inside `RetentionCache` (`SessionScope.retention`, way 3 `WrittenQueryKind`), bypassed when
   excluded modules have no matching root entries and safe on cold query-store restarts where `ProgramUnitsMark` is not yet built.

### Reuse audit and named exceptions

Every retained mechanism in the compiler now falls into one of the three canonical ways or the explicit exceptions below.

**The three canonical ways (in `QueryDatabase`, each declaring its `QueryMemoryClass`):**

1. *By its reads* (`ComputedQueryKind`, `RecordedQueryKind`, `QuerySummary`, `IrFunctionValues`, `IrNamedHelpers`, `IrStageFacts`):
   - Inputs and frontend facts: `BuildInputs`, `DeclarationFacts` (unit reads and `ModulePrintTables`), `StoredPurity`,
     `irGeneration`, `irObjects`, `initializerInputs`, `loweringFacts`, `staticReferences`, `declarationKeys`, `moduleNames`,
     `programNames`, `canonicalModules`, `aliasUniverse`, `modulePrunes`, `ownerSpecializations`, `typeUses`, `ParallelSafetyCache`,
     `moduleGraphFacts`, `reachabilities`, `ObjectPublication` (`PublishedObjects`), and `UnitIrFacts`.
   - IR stages and backend per-function queries: `IrStageQueries` (all per-function stages, shared stages, and `ir-settled`),
     `IrStageFacts` (with `IrVerifyAnswers` and `HlLoweringAnswers`), `IrNamedHelpers`, `IrContributionSummary`, `IrFunctionValues`
     (`edgeLists` and pass contributions), `IrInlineQueries`, `typeEncodings`, `laneKinds`, `StaticInitializationKept.boot`, and
     `HlFunctionQueries` (`lowered`, `abi`, `natives`, `fieldStores`, `sharedCalls`, `sharedHelpers`, `enumUses`, `plainTableUses`).
2. *By a reason* (reachability walks with first-giver records):
   - `DemandedBodies` (`SessionScope.demandWalkGivers` / `EdgeGivers`), `ProgramUnits` (`SessionScope.programUnits` /
     `ProgramUnitsMark` + `EdgeGivers`), and `IrWalkMemo` (entry prune, dispatch walk, representation choices, post-inline null
     fold reachability, `HlPlainBuild.reachable`).
3. *By comparison* (transactional `WrittenQueryKind` / `IrWarmCache`, rolled back automatically by `QueryDatabase.rollBack`):
   - `SessionScope` written values: `pipelineSnapshots` (`PipelineSnapshot`), `pipelineInputs`, `registrations`, `retention`
     (`RetentionCache`), `openedStructures` (`OpenedStructuresCache`, using `changeInPlace` on in-place refreshes), `linkedIndices`,
     `assemblySnapshots` (`AssemblySnapshot`), `units`, `demandGivers`, `unitChecks`, `loweringChanges`, and `ProgramPurity`
     answers.
   - `IrStageMemos` `IrWarmCache`s (all 30, including `dispatchWalkCache`, `classIdsCache`, and `valueDeclarationsCache` moved in
     gap 4) and `HlFunctionQueries` warm caches (`lastLowering`, plus `sharedCallsCache` and `nonNullFields` moved in gap 4).
   - Persisted store kinds: `StoredModules`, `BuildResults`, `StoredPipelineSnapshot`, `StoredHlSections`, `StoredHlManifest`,
     `StoredHlcUnits`/`StoredHlcManifest`, `StoredWasmUnits`/`StoredWasmManifest`.

**Named exceptions:**

| Exception | What it holds | Why not one of the three ways | Owner & invalidation | Memory accounting (`SessionMemoryReport`) |
|---|---|---|---|---|
| **Live running-module state** (`HlModuleAssembler`, `HlFunctionCache`, `HlSymbolTable` published prefix, `SessionState.classIds` / `rehydrationBaseline`, `WasmBackendSession.patchState`, `CompilerPublication`) | Published slot/code layout, section digests, class ids, and up to `RETRACTABLE = 3` snapshots | Input state that live patches apply to or retract to, not a recomputable cache | `HashLinkBackendSession` / `WasmBackendSession` / `Compiler`; candidate copy & `CompilerPublication.retract`; archived snapshots trimmed by `clearSnapshotCache()` | `state.backend.hashLink` / `state.backend.wasm` (`Output`), `compiler.publications` (`History`) |
| **No-edit build shortcut** (`Compiler.cachedCompileResult`) | Last `CompileResult` for the current `inputRevision` and compile settings | Avoids opening a transaction when no input changed; disabled when publication tracking is active | `Compiler`; invalidated on any `inputRevision` bump, setting change, or new build | `compiler.cachedCompileResult` (`Output`) |
| **HashLink section & lowering wire state** (`HashLinkBackendSession.sections` / `HlSectionCache` / `HlValidationMarks` / `HlSectionEncoderScratch`, `loweredTables`, `snapshotCache`, `placedSources` / `placedAnchors`) | Encoded section bytes, dense layout, validation marks, single-section encoder scratch, source anchor refcounts | External wire/section encoder state and dense relocation tables whose lifetime is tied to the last plain build | `HashLinkBackendSession`; copied per candidate (`forCandidate`), superseded by `HlSectionCache.following` and `HlLoweredTables.serial` | `state.backend.hashLink` (`Output`) |
| **On-disk artifact caches & backend fingerprinters** (`CompilationUnitCache` / `CompilationUnitSession`, `WasmUnitCache`, `CUnitCache`) | Content-addressed `.hxcu` package artifacts on disk (ADR 0005); build-local 128-bit backend fingerprinters | `.hxcu` is a cross-session disk cache; `WasmUnitCache`/`CUnitCache` are build-local codecs writing into `StoredBackendUnits` (way 3) | Disk cache pruned by size/mtime; fingerprinters live for one backend `assemble` call | Disk-only / `StoredBackendUnits` (`Output` in `QueryDatabase`) |
| **Frontend candidate state & derived table accelerators** (`SessionState.modules` / `ModuleState` / `ModuleSessionRecord`, `TypingWarnings`, `semanticProgram`, `lastTypedProgram`, `typedDeclarations`, `lastProgramFacts`, `lastBuild`, `ProgramTyperReuse`, `AssemblyOrder`, `ProgramObjectOrder`, `IrTypeDescriptorsKept`, `IrDeclarationTablesKept`, `IrIndexTablesKept`, `StaticInitializationKept` class-order cache, `IrStageMemos.closedTagNames` / `closedChanging` / `lastClosedReflectable`) | Per-module parsed/typed/IR state, warnings, candidate-owned semantic/typed programs, and zero-overhead positional/table lookup accelerators | Candidate state is rolled back by `SessionState.copyForCandidate()` (and `pendingDeclarationRollback` for in-place `DeclarationIndex.patchClasses`); accelerators validate directly by object identity or version stamps and hold derived views of canonical outputs | `SessionState` / `IrStageMemos`; cleared by `releaseRetained()`, `releaseGeneratedIr()`, `IrStageMemos.clear()`, or object-identity mismatch | `state.modules`, `state.semanticProgram`, `state.lastTypedProgram`, `state.irAuxiliaryTables` (`Recomputable`) |
| **Interactive editor & driver caches** (`SessionState.editorModels` / `EditorModels`, `AnalysisTransaction` fast path, `CompilerSession` `sourceReads` / `sourcePlaces` / `functionMap` / `descriptors` / `lastWritten*`) | On-demand LSP semantic models (off until queried), file-stat text cache, output map/descriptor sidecars | Editor models are checked against `inputRevision`, `SourceFile`, `EditorTyping`, and `SemanticResolutions`; driver caches sit outside the compiler around filesystem I/O | `SessionState` / `CompilerSession`; reset on configuration change or `CompilerSession.reset()`, pruned on every `prepare()` | `state.editorModels` (`Recomputable`), `session.sourceReads` (`Decides`), `session.functionMap` (`Output`) |
| **Pre-typing conservative helper-retention filter** (`ModuleFunctionEdges.stillCalled` / `stillCalledCached`) | Transient answer of whether a shared helper used by a retyped unit is still called by staying units | Runs before typing (when `ProgramUnitsMark` may not exist, e.g., after a query-store restart); per-module helper-call cache already lives in `SessionScope.retention` (`RetentionCache`, way 3) | `FrontendTypingPhase.helpersMadeAgain`; authoritative post-typing liveness remains `ProgramUnits` (way 2) | `session-retention` (`Recomputable` in `QueryDatabase`) |
| **Process-wide immutable interning tables** (`IrSymbol`, `IrTypeIds`, `SymbolTable`, `SourceSpan` file table) | Interned symbol/type ids and file spans | Process-wide immutable tables whose answers never change (`@:processWide`) | Process lifetime; source file texts retired by `Compiler.retireSources()` | Governed by gap 3 compaction |

## Order

1. **The unit kinds (4, steps 1 and 2).** Done.
2. **Visit counts (1, step 1)**, done, **and the member edit's list (2, step 1).** They say which conversion pays; no design rests
   on a guess.
3. **The change through the pipeline (1, steps 2 to 6), the front end and the backend first.** Every edit gains.
4. **Finer facts past the front end (2, steps 2 to 5).** They need gap 1's change to carry entries, or the next stage compares
   everything again.
5. **Memory by kind (3).** Step 1 can go at any time. The rest follows, as gap 1 decides which forms the stages still need.
6. **The remaining mechanisms (4, steps 3 and 4)** go with the stage each belongs to.

Each step stands alone. It lands when the edit replay and `--check-reuse` pass, no kind of edit is slower, live memory does not
grow, and what it replaces is deleted in the same change.

## Not planned

- **A new pipeline or query system.** The gaps are in what flows between stages, not in the stages.
- **Dropping the unit cache.** Measured, and it pays for itself.
- **Saving live objects to disk to save memory.** Reading one back costs about what making it again does.
- **A second scheduler, cache or change format** beside the ones above. A step that needs one is designed wrong.

## What the earlier plans became

| Item | Outcome |
|---|---|
| Everything kept has a recorded reason (2026-11-25) | done for units, helpers and walks ([PROGRAM_UNITS.md](PROGRAM_UNITS.md), REACHABILITY_REUSE.md); the rest is gap 4 |
| One reuse engine (2026-11-25) | the stages run on it (QUERY_ENGINE.md); the rest is gaps 1 and 4 |
| Stable output indices (2026-11-25) | replaced by module sections |
| Lifetimes of process-wide tables (2026-11-25) | measured: about 40 KB of dead entries a commit; the compaction is gap 3 |
| Gates in CI (2026-11-25) | done: `compiler-guards.yml` runs the perf guard, the edit replay and the restart checks |
| Simplifying incremental compilation (2026-12-15) | done for ordinary generic methods (ADR 0042); specialized classes are gap 2, step 5 |
