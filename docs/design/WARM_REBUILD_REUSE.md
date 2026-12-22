# Warm rebuild reuse

Status: in use. A warm build reuses the lowering, the verification and the IR stages already moved onto bodies; moving the
rest of the passes is the query engine's work ([QUERY_ENGINE.md](QUERY_ENGINE.md), [IR_PASS_INVENTORY.md](IR_PASS_INVENTORY.md)).
The open items are at the end.

A warm build is a build in a compiler session that has built before: the compile server, the language server, or a
`haxeon build` that reuses its worker. The rule is ADR 0003 decision 10: a warm build's output is the bytes a fresh compiler
makes from the same sources, and its work is proportional to the edit.

## What a warm build reuses

- **Typing:** only what changed is typed again (`LAZY_DECLARATION_TYPING.md`); a unit not typed again keeps its records,
  anonymous types included.
- **The whole pipeline, when nothing it reads changed:** `PipelineSnapshot` holds everything the IR pipeline read (the typed
  functions' IR, the program tables, the environment). When the snapshot and the lowering environment both equal the last
  build's, the build keeps the last final IR and the last module bytes, and only writes them (`reused: ir+module`).
- **IR stages on bodies:** each per-function stage keeps what it made of each function in the session's query database, with
  the facts it read (`IrStageQueries`, `IrStageFacts`), and reuses it while the function and the facts are unchanged. The session caching model is in
  [IR_CORE_COLUMNS.md](IR_CORE_COLUMNS.md#session-caching-model). A stage that runs once per value-array element shape (the
  element's rewrite and its scalar lowering, `IrValueArrayProgramRewrite`) runs on the functions that shape may select alone:
  the functions are placed by the element shapes their types name, from the array types the session's summary keeps of each
  (`ARRAY_TYPES`) or else their own summaries, a function a shape's rewrite changed or added is placed again, and a function
  with dynamic views left goes to the next shape's rewrite (`ValueArrayFunctionIndex.select`). So a function naming no value
  array has no memo per shape, and a shape costs nothing per unrelated function (`ValueArrayLoweringSelectionMain`).
- **Whole-program walks:** every kept walk is a kind of the session's database (`IrWalkMemo`), whose memo of its result
  reads keys of the kind: the program's tables, what its caller gave it (roots, settings, root types) and the role of each
  function as one key, and per function its signature and its summary. A build reuses the result while none of the keys the
  walk read changed: a function it did not reach adds nothing through its body. The type-aware walks summarize a function as
  `IrEdges`, the HashLink plain build's walk and table trim as `IrEdges` (`HlFunctionQueries.plainReach`); the enum
  escape reaches follow no function's edges and give the closures and map stores they read as inputs.
- **Liveness per function:** what the prune and the readers of the dispatch walk read of a walk is each function's liveness, a
  value per function of the database (`IrLiveness`); a walk that ran again and reached the same functions changes none, so they
  keep what they made ([REACHABILITY_WALK.md](REACHABILITY_WALK.md#liveness-per-function-on-the-query-engine)).
- **Steps over the final IR:** what the HashLink backend's whole-program steps read of each function alone (its ABI signature,
  the natives its rows call, its field stores, its form with shared runtime calls, the enums it may box) is a kind of the
  database kept while the function is the same object (`HlFunctionQueries`).
- **Inlining:** what the inliner made of each function is a kind of the session's database (`IrInlineQueries.forms`), whose reads
  are the forms of the callees it spliced, what a caller reads of each callee before its form (`IrInlineQueries.callees`) and the
  facts it read (`IrStageFacts`); a callee inlined again to the same form holds its callers. With each memo, by the kind's slot, are
  the version of the function it was made from, its cleaned form and whether its inlining left the source as it was
  (`IrInlineQueries.cleanedSource`), all read only while the memo is the one they were kept with. What a build published, by
  function the function it was given and its published form, is a value written in the build's transaction
  (`IrInlineQueries.runs`, a `WrittenQueryKind`): the next build reports the functions whose form differs from it, so their
  lowering and patches are made again, and keeps the published object for a form that is the same. A run over the same functions,
  few of them changed and none in what it calls, inlines only the functions that changed or whose memo was not made from them
  (as after a build that was not taken), those whose memos read what changed of them, and the callers their forms reach
  (`IrInliner.runFast`, from who read what for the run's layout, `IrInlineLayout`).
- **The program index's tables:** the lookups over the objects and interfaces (by name and `SymbolId`, bases, subclasses,
  implementors, method resolution: `IrClassTables`) and over the enums (`IrEnumTables`) depend on nothing but the elements
  of their arrays. Each is made from a copy of them, and the session keeps those the last build used (`IrIndexTablesKept`,
  in `IrStageMemos`), so an index over arrays with the same elements, in order, takes the kept tables instead of making its
  own. Every stage of a warm build is given last build's declaration object for everything nothing changed (the frontend's
  tables, the prune's and the stages' memos), so a body edit of the compile-speed benchmark's program makes none. An index
  hands the kept tables on to another program's index through `adopt`, which `IrProgram.keepFacts` and `copy` call, and the
  assembly's index gets them from the assembler. A build that checks its reuse makes its own.
- **Lowering (HashLink):** a function is lowered with its requests to the symbol tables recorded (`HlLoweredFunction`).
  What lowering made of each function is a kind of the session's database (`HlFunctionQueries.lowered`), whose reads are the
  facts lowering read. A function whose IR is the same and whose facts hold is kept as the build that lowered it made it (`HlLink.relocate`, `HlCode.relocations`), and a build whose metadata
  tables and function layout are the last build's extends the last build's tables (`HlLoweredTables`), so a kept function
  asks nothing. The module is written as sections that name entries by key, so cold and warm output are equal without
  making the tables what a cold build's order would ([MODULE_SECTIONS.md](MODULE_SECTIONS.md), section 3). What lowering
  reads about other entities goes through `HlLoweringView`, which reads each as a fact of the database, and a changed answer
  lowers the function again. A live build keeps its append-only tables and trusts every lowered function it is not told to regenerate.
- **Verification:** a function stays verified while it and what the verifier read about the rest of the program
  (`IrVerifyStage`, facts of the session's database) are unchanged. The program-level checks are kept across edits that
  leave the declarations the same (`IrVerifyAnswers.reusedPrepare`). The stage driver tells a pass's whole-program step
  which positions changed since the stage's last run (`IrFunctionPass.prepareRun`, `IrStageRun`), so when the kept program
  holds that run's functions, the verifier compares only the functions that changed (`IrVerifyFunctions.planChanged`), not
  every function. `--check-reuse` takes no fast path, but the driver still computes the changed positions, and the
  verifier compares the program it updated from them with one prepared afresh. The whole-program choices of the scalar
  arguments, scalar closures and the nullable and optional scalar flows settle their walk's reads the same way
  (`IrWalkMemo.settle` given the `IrStageRun`): told the positions since the run they last settled, they compare those
  alone, and `--check-reuse` compares every other position with the one they hold.
- **Module validation (HashLink):** the validator checks a lowered function once (`HlFunction.validated`). It checks a
  source snapshot once while its hash holds the same content object (`HlValidationMarks`, by hash: HashLink bytes are no
  object, so an identity table over them never finds a key). `--check-reuse` hashes every snapshot again. A function keeps
  the anchors of its source text (`HlFunction.snapshotAnchors`), and a relocated copy shares them, so the snapshots a module
  needs take a few anchors per function, not a walk of every debug location.
- **Positions:** an IR location counts from its anchor (`SourceAnchor`, `SourceLocation`), the member declaration it lies in
  (a method, a field, an enum constructor) or else the whole file: its offsets and lines are distances from the anchor's start,
  its columns the file's, and it names no file hash. So lines moved above a declaration change no function, and code the
  inliner copied keeps its callee's anchor, so moving the callee changes none of its callers. Lowered code keeps its
  locations so (`HlDebugLocation`); writing the module places each anchor in the build's sources (`SourceAnchors`, from the
  parse of each file, `SourceFile.declareAnchors`): the line tables, the opcode spans and the snapshots they name. A section
  is kept while what it reads, its functions' anchors among them, reads the same (`HlSectionCache`), and a build reuses the last module only while its sources are the same (`CompilationContext.sourcesKey`). A function whose code
  holds a line as a value, the `SourceLocation` a call passes, does change. Names the generator gives its own locals are
  numbered within the function (`IrBuilder.internalLocal`), not taken from offsets, and so are the temporaries the parser
  and the typer make, which reach the IR as the names of phis: the parser numbers its own (a try expression's value, a `??`
  or `?.` operand, a compound assignment's receiver and index) in source order within the body they are written in, apart
  for each depth of lambdas (`Parser.temporaryName`), and the typer numbers its own within the function, lambdas included
  (`TemporaryNumbers.name`). A live module keeps the code of functions an edit removed; their anchors are placed where the
  session last placed them (`SourceAnchorHistory`). A live build that renames lambdas to follow an edit (`LambdaAlignment`)
  lowers the renamed functions and the code reaching their slots again, without patching them (`HlModuleAssembler.renamed`).
  A build's `SourceAnchors` starts from the last successful build's placements (`HashLinkBackendSession.placedSources`):
  only the anchors of files whose `SourceFile` changed, and those the history placed, are placed again. The two builds share
  the tables' chunks copy-on-write, so a failed build leaves the last one's placements as they were. Forgetting a changed
  file's anchors records the last build's places in the history, so an anchor the new text lacks is where the last
  successful build put it. `--check-reuse` compares every taken placement with the sources' and places the fresh assembly's
  anchors afresh.

A failed or rejected build leaves every cache as the last successful build left it, or none: a build works on a copy of the
`SessionState` it started from, and what its units read, what its inliner published and what the session scope keeps for the next
build (the pipeline snapshot, type uses, reachability, HashLink function indices, assembly snapshot, program units, ...:
`SessionScope`) are written in a transaction of the session's query database that only the build taken commits, and that a build
not taken undoes as it ends ([QUERY_ENGINE.md](QUERY_ENGINE.md), "Results computed outside the engine" and "The session scope's
values as written values"). A memo a computed kind holds is a function of its reads, whichever build made it, so a rollback keeps it, and a reader
that starts from a written value checks that the memos it takes were made from what it is given. The IR stages' warm caches
(each stage run's last input and slots, the liveness each walk published, the whole-program steps' last inputs and outputs) and
the program purity are written values too, of which a build not taken leaves none where it wrote or changed one: they say what
memos hold, which that build may have changed ([QUERY_ENGINE.md](QUERY_ENGINE.md), "The IR stages' warm caches as written
values").


## Typing: recorded reads

A typed unit (a function body, a field initializer `Class.__init.x`, a shared unit: a specialization or an inline constant) is
typed again exactly when something it read changed. The typer records what each unit reads; nothing is inferred from syntax,
and no edge between declarations is kept by hand.

- **Facts.** What a unit can read is a fact: an aspect of a declaration or of the program, by name
  (`DeclarationFacts`). Every module-level function is named after its module (`Mod.f`, `pack.Mod.main`), the entry's `main`
  too, so two modules never share a function's name: entries that each declare a `main` share no fact, print or unit
  record, and a program's entry is whichever function its module gives (`ModuleOutline.entryPointOf`). The aspects are a
  function's signature and its body, a type's shape (what a reference to it means:
  kind, type parameters and constraints, base and interfaces, metadata, and for a value type its fields), a class's members
  (its fields, and its methods by name and kind; an enum's constructors), one enum constructor (its index and parameters), a field's initializer, a callee's purity and
  never-returns answers, a source file's snapshot (a default argument copied from it), every declaration of a kind (for code
  that searches them all), the kind of declaration a type's name is (`FactAspect.TypeKind`), and a unit (what a unit read, for
  the units whose result others take: an inferred declaration, a specialization, an inline constant).
- **Prints.** When a module's canonical declarations are made again, each fact's print is compared with the one the
  module's last declarations gave it (`DeclarationPrints`, `CanonicalDigest`): a 128-bit digest of the canonical form,
  where names are resolved, with positions as lines where code copied into a reader carries them. Each module's prints, not
  the trees they were made from, are a written kind of the session's query database beside the facts
  (`DeclarationFacts.prints`, `ModulePrintTables`): set in the build's transaction, undone with a build that is not taken, and
  kept by a query store, so a restarted build compares its declarations with the last process's. A body whose text, line and
  scope (the names every module sees, the module's imports and declarations) are unchanged keeps its print without being
  walked. A fact also names the facts its meaning goes through: the kinds of the types its declaration names
  (`FactAspect.TypeKind`, an entry of the declaring module's prints), and a typedef's or abstract's kind goes through its
  shape, which a type naming it expands. A class, interface or enum is named, not expanded: its readers read what they use of
  it themselves. So a typedef edit reaches the readers of every signature naming it, and an enum constructor added does not
  reach the callers of a function whose signature names the enum. For a known class in its signature, a function reads the class shape and any generic
  representation dependencies. A field lookup records the name on each class it searches, including misses,
  so adding a shadowing field invalidates inherited reads. Method calls track the selected signature.
  Operations that enumerate members still depend on the full member list.
  What uses a generic class reads the members that can decide how the class holds its type parameters (`GenericOwnerMembers`):
  a method counts when a type in its signature or body holds a parameter inside another type, or when its result is inferred.
  So a method that only takes or gives a `T` is added, changed or removed without typing the class's users again, and one that
  comes to hold a `T` in an enum or a structure is one of those members from then on, which types them again.
  For explicitly typed generic methods the call check compares the signature, types mentioned in the body,
  writes to parameters and iteration aliases. Inferred signatures keep the entire position-independent body.
  A specialization still reads the position-sensitive body for debug mappings and generated names. When
  only the implementation changes, a retained caller can schedule a rebuild from the saved request. It belongs
  to its unit record. Removing or rolling back the record also removes or restores the request.
  The typer resolves the current declaration and shares one output across retained and newly typed callers.
  The query store preserves supported requests across restarts. A source edit before the first build
  can invalidate the saved code while leaving the request usable after its reads have been checked.
  A missing request forces normal caller invalidation.
  All changed reads must qualify for this exception. See [ADR 0042](../adr/0042-results-are-owned-by-stable-identity.md).
- **Revisions.** Every build has a revision. A fact keeps the revision its print last changed at; a unit keeps the
  revision it was typed at and the facts it read. A unit is current while no fact it read, or that one of those goes
  through, changed after it was typed, with the latest change of each fact found once per build (facts that go through each
  other are one component). Invalidation checks only the units that may have read a fact changed since the last check
  (`DeclarationFacts.unitsReading`): the facts log their changes by the revision each was made at, and the facts' kind keeps
  who read what with the units' records (`RecordedQueryKind.readersOf`): each module has a Bloom filter of what its units read
  (`ReadFilter`), so the units of the modules whose filter may hold a change are checked, and a unit that read one leads to
  the units reading it, by exact edges; so are the units the last check found changed, of which one no build types again (an initializer
  whose field is gone) stays changed. A filter only grows, so it holds every record a rollback can restore; the filters are built again once
  they took twice the reads they were built with. Where the last check stood (its point in the log, a revision, its modules and the units it
  found changed, `DeclarationFacts.UnitCheck`) is a written value of the session's database (`SessionScope.unitCheck`), undone
  with the records it vouches for when a build is not taken. A build whose modules were not all in the last check, or whose
  changes the log no longer reaches, or that keeps no session, checks every unit. A build in which no fact changed checks nothing.
- **Purity and never-returns answers** are kept with the session (`ProgramPurity`), as the greatest fixpoint over each
  walked function's dependencies, and brought up to date in proportion to the edit: the functions of the modules made again
  and those that read a changed fact are walked again, and when what one depends on comes out otherwise the fixpoint is
  settled again over the functions that can reach it. Only the answers that moved move their facts (`FactAspect.Purity`,
  `FactAspect.NoReturn`). The answers of a function that left the program with its module (another entry built) are kept
  aside rather than forgotten, so its facts do not move on the way out and do not move back when it returns
  (`ProgramPurity.outsidePure`, stored with the session). `--check-reuse` compares them, and what each function was found to
  depend on, with `PurityInference.infer` run anew.
- **Where reads are recorded.** At the typer's lookups: the declaration tables (`DeclarationIndex`, the signature tables),
  name resolution, the declaration types (`DeclarationTypes`), purity and never-returns answers, inline constants and
  default arguments. A cached answer is recorded on every use, not only when it is computed. A read outside a unit (program
  set-up) records nothing.
- **Coarse rule, as reads.** An inferred declaration's signature names its own unit, so a reader is typed again when
  anything the declaration read changed (`LAZY_DECLARATION_TYPING.md`, "Coarse rule first"). A caller of a generic
  function reads the specialization's unit. A change to the call inputs above or to another dependency
  of the specialization causes the caller to type and request the specialization again. A generated helper (an equality, hash, enum method or interface
  adapter, a `Flags` or raw-value enum member, a copy from `Dynamic` to a structure) is a unit as well, recording what
  making it read, and the code asking for it reads its unit (`TypingSession.requestHelper`): a helper is made only from
  requests, so an edit to a declaration it is made from (an enum constructor added under a `Type.enumEq`) types its requesters
  again, which ask for it again. A helper asked for again from the same origin is the last build's while none of its reads
  changed, when typing it made nothing but its function and the helpers it asked for (`UnitReads.standalone`,
  `TypingSession.keptHelper`): those it calls stay with it through the prune, and a function typed to the object its module
  holds keeps its IR. A wire codec serves every root reaching its type, so its requester reads the wire shapes the codecs
  are made from itself.
- **Soundness.** A missing read keeps a stale body: `--check-reuse` and the edit replay (`tests/integration/test-edit-replay.py`)
  are the checks. A failed build may move the revision a fact changed at, never a unit's record, so the units typed before it
  are typed again; its prints are undone with it. What the facts go through moves forward with their revisions, so a module
  whose prints a rollback restored is printed again from the state's declarations by the next build that keeps it
  (`ModulePrintTables.stale`), and its facts go through what those declarations name.

## Files added, removed and renamed

A session is a session of its configuration: target, build mode, defines, options, FFI interfaces, entry, roots and
package roots (`CompilerSession.identityOf`). The request's list of files is not part of it: a file added to the list, one
removed from it and one renamed are changes to the program, taken as an edit is.

- **Added:** the manifest loader places the file and adds its module (`Compiler.update`), which enters the module set's
  changes (`SessionState.moduleSetChanges`): the modules whose name resolution read its name (looked for and not found, a
  package listed) resolve again (`FrontendGraphPhase.resolveAgainAfterModuleSetChanges`), and its declarations enter the
  facts as new.
- **Removed:** a file the last load placed and this one does not leaves the program (`SourcePlaces.leftSince`,
  `Compiler.removeModule`), unless a file of this load gives the same module (a file moved between roots). So does a module
  read from a root whose file is gone (`CompilerSession.prepare`). Its prints leave the facts as removed declarations do
  (`SemanticAssembly.moduleSetFacts`), what read them is typed again, and its source text is released once the build that
  drops it commits. A file left on disk under a root is found there by name, as a new session finds it.
- **Another entry built:** a module the session still holds but this program does not reach (the other entry of an editor
  switching between two) is not removed. Its prints stay and are parked with the revision it left at
  (`ModulePrintTables.parked`, stored with the prints); only the kind facts its declarations count in move, for the code
  that searches every declaration of a kind. When it comes back, only the facts whose prints changed while it was away
  move, with those kind facts again, so a session switching between entries types nothing again once both are built.
- **Renamed:** a removal and an addition in one build.
- **A failed build** after such a change runs on a candidate state, so the session keeps the change pending and the next
  build takes it again.
- **The query store** is the configuration's too, so one store serves every set of files: a new session loads it, restores
  the modules whose files are unchanged and types the rest. Its stored result (`BuildResults`) records the files the build
  named and answers only a build of the same files.

## The editor in a check's session

The language server answers from the session `haxeon check` keeps while its compile server runs (ADR 0003 decision 9): its
background diagnostics and those pulled for a document or the workspace (`CompilerServerProtocol.Analyze`), every query that
reads one file's typing (`Query`: hover, completion, definitions and type definitions, document symbols, signature help,
highlights, semantic tokens, code actions, inlay hints), and every query that reads the program (references, implementations,
rename, workspace symbols, call and type hierarchies), found through `<build>/.haxeon/check-session.json`
(`editor.lsp.CheckSessions`). The editor's own compiler stays cold for them: its `LanguageService`, with the compiler and any
build or base cache it loads, is made only when it first answers a request (`LspProtocol.localService`), and given the
workspace's sources, the open documents' text and the active configuration only then; until then those are kept in
`editor.lsp.EditorSources`, from which the session's files and overlays are sent. While a session serves every request, the
language server makes no compiler and loads no module.

- **Overlays:** unsaved buffers are the session's text only while the request runs (`CompilerSession.withOverlays`): the text
  read from disk is put back whether it succeeded or threw, a query store a build left owed is written before the first overlay
  goes in, and none is owed after. A check, build or query after it reads the files, and types again what the overlays changed,
  as it would an edit.
- **Semantic models on demand:** a check makes no semantic models and keeps no tokens. A query reads models made in the session
  for what it reads (`compiler.semantic.EditorModels`, which `SessionState` holds and its copies share): a model of each
  module's declarations, without tokens, for the workspace's name resolution and scans; a module's typed signatures once one of
  them is asked for; and, for the module the query is in, a full model lexed again, with its type references bound, whose typed
  bodies are indexed one at a time as queries reach them. The models are the cache's, never the modules'
  (`ModuleState.semanticModel` stays null), so a check's fast paths and its query store are what they are without an editor, and
  none is made before an editor queries the session (`Compiler.enableEditorModels`). A model is kept while its module's syntax
  tree is the one it was made from; what it says of types, while the session's input revision is the one it was indexed at, or
  while at another revision it would index the same: its module's text (its `SourceFile`, which an edit, an overlay and its
  restoring each replace) and revision are the same, the typing gives the module the same typed functions, inferred
  signatures and field initializers (`EditorTyping`, by identity), and each name its index read resolves in the workspace as
  it did (`SemanticResolutions`: uses, calls, type references, imports and supertypes, enum cases). Its indexed bodies are
  kept with it. A model made again for another revision takes the tokens lexed before while its module's text is the same,
  and binds them anew against that revision's typing: a request with an unsaved buffer lexes that buffer's module, and the
  one it restores, alone, and indexes those and the modules whose typing or reads it changed.
- **Queries of the program:** one that reads the program (`EditorQueries.readsProgram`) types each of the program's own
  modules, not only its file's. References, rename and calls read every body: their analysis types again the bodies the session
  holds none of in each of those modules, and each gets a full model with every typed body indexed
  (`LanguageService.indexLeftOutBodies`). The standard library's modules and packages' get none: no use of the program's
  declarations is in them. A rename, and its preparation, are refused when that typing fails, as an unresolved name or a module
  typed from other text would hide uses.
- **Hierarchy items:** a served call or type hierarchy item names its symbol (`identity`) and the document it was prepared in,
  not a revision: overlays move the session's revisions on each request. Its calls or types are asked of that document's
  session by identity; an item that is gone, or a session that no longer answers, is reported as changed (content modified),
  and the editor prepares the item again.
- **The current text only:** a model indexes the functions typed at its module's current revision. The query's analysis
  types the queried module's bodies the session holds none of (a query store kept them, or no build reached them), and a
  failed typing leaves the units as they were, typed from other text, so it keeps what it typed of the failed bodies too
  (`AnalysisRequest.readsBodies`, `TypingFailure.typed` and `partial`); the models index those in their place
  (`EditorModels.recover`).
- **Required documentation:** a check of a package that requires its documentation sends `--require-docs`, and its session's
  analyses report E1032 for each analysed file of a module the check describes (`CompilerDriver.requiresDocumentation`), from a
  description of that one module in the semantic program the overlaid typing made (`DocumentationCoverage.ofModule`), the same
  description the editor's own compiler makes; a typing that fails reports its errors alone. Such a package may have no entry, so
  an editor's analyses and queries require one only when the check names it. The editor's own compiler makes its declarations
  from the text it analyses (`AnalysisRequest.describesDeclarations`): the one-module fast path keeps those of the text before,
  whose doc comments and positions a description reads.
- **A busy server:** an editor's request waits behind a build. An editor that gives up (its request cancelled) closes the
  connection, and the server drops the request unserved (`CompilerServer.requesterGone`). A query is not a compile: no
  collection follows it.
- **Fallback:** `haxeon lsp --no-server`, no linked server, a link older than the project's manifest, a server that is gone,
  and a file the session's program has not loaded are answered by the editor's own compilers, which are given what changed since
  they last answered right before they do. A workspace diagnostics pull analyses in the editor's compilers the modules no session
  served.
- **Syntax alone:** folding, selection ranges, formatting and document links read the open document's text, lexed (and parsed,
  for selections) with its configuration's defines (`compiler.service.SyntaxFeatures`): no compiler, the session's or the
  editor's, loads anything for them. A document link opens a workspace module or a standard library file.

## Demand from retained code

`FrontendTypingPhase` takes roots from module summaries or scans the current modules when
the index cannot resolve an affected module. A summary is current only while both the module
and its unit table version match. A build can publish a generated helper into a new module
after that module was first indexed.

Both paths feed `RetentionDemand`. It marks each specialization before following its requests.
A unit names what its IR names. One typed by a build that did not lower it (an analysis, `ModuleUnit.irPending`) has no IR
for it yet, so until it is lowered it names the enum specializations its typing made (`ModuleUnit.enumSpecializations`):
otherwise the first compile after an analysis would drop a specialization only such a unit makes, and nothing would make
it again while the unit is kept.
A function typed again names nothing before typing: what it asks for, typing asks for again, and a shared helper it used
counts only where something that stays still uses it (`ModuleFunctionEdges.stillCalled`). A function leaving the program
counts the same way (`FrontendTypingPhase.withFunctionsLeaving`): one of a module the last build had and this one does not,
and a library body the demand walk no longer reaches (`wholeReach`). An enum's creator, which code asks for by the enum's
declaration, makes the enum's specialization at `Dynamic` arguments that often nothing else names: kept, it names that
specialization when asked for, as typing it does (`EnumEqualityGenerator.generate`).
A retained class brings in its methods and their calls. A retained enum brings in its helpers.
A cycle with no remaining root contributes nothing. The worklist uses fact IDs within the current
build and does not recurse through the compiler’s call stack.

## Rules

- A shared generated artifact's attributes are a function of its subject, never of the code that asked for it.
- No name contains a counter the process keeps across builds; temporaries are numbered per function.
- A shared artifact is ordered by a stable key (its name), never by creation or map order.
- Code that may change what a warm build reuses needs a warm-equals-fresh case.

## Checks

- `--check-reuse` computes every reused result again and compares, naming what differs.
  For retention, it rescans module IR and unit records independently of the index, then checks
  both missing and extra classes, enums and function specializations. It also checks the cached
  helpers and owner specializations against the current objects.
- `tests/compiler/RetentionDemandMain.hx` exercises a 12,000-unit cycle, removal of its root,
  and deliberately inconsistent inputs to the checker.
- `tests/compiler/WarmRebuildReuseMain.hx`: a warm build after each kind of edit equals a fresh build, and a build with no
  edit reuses everything.
- `tests/tooling/LspCheckSessionMain.hx`: the editor's analyses and queries (each kind, and pulled diagnostics) in a check's
  session, with saved files and with unsaved buffers that change a signature, declare a function or a local, leave a string
  unclosed, or do not parse; references, rename, workspace symbols and hierarchies read the buffers across files, a rename of
  a program that does not type is refused and a hierarchy item only a buffer declared is gone with it; a check and a query
  after each read the disk, single-file queries make a full model of their own module alone and references one of each of the
  program's own modules, queries leave the session's modules without models or tokens, a session restored from the query store
  answers, and the language
  server falls back to its own compiler with `--no-server`, a stale link or a server that is gone.
- `tests/tooling/SourceManifestChangeMain.hx`: a session stays warm when a file is added, removed, renamed, moved between
  roots or deleted under a root, and after a build such a change fails, and each build equals a new session's under
  `--check-reuse`; a query store outlives a change to the files and answers only the same files from its stored result.
- The checked suite builds every program a third time (`Main --warm-edit`): it appends a function nothing reaches, then a
  kept one, then moves both inside the file, rebuilding in one session each time; every rebuild must equal a fresh build.
- The program-case runner builds every program as a live build and as a plain build (`Main --plain`), since only plain
  builds prune.

## Open items

- **Live builds are not pruned.** A live host can call any function by id, and a patch cannot add or drop functions and
  class-table entries. Pruning them needs a rule for host-called functions (the live protocol on the entry class: `start`,
  `tick`, `close`, `saveState`, `restoreState`, `liveRelease`, `liveRebuild`), keeping every constructor, every function the
  running module holds, and each class's `__liveinit` with its class without making it a root. Functions a live build
  drops are settled: they keep their slots, since a patch cannot remove one, but once the patch that guards them applies
  no stored closure reaches them, so the session keeps their signatures and lowered code and not their IR ([live patching internals](../internals/LIVE_PATCHING.md#what-a-patch-can-add)). Retired functions an adapter serves stay whole, since stored closures still call them.
- **Pruning is per class, not per method.** A reachable class keeps all its methods, because its class table is built from
  the method list; a method can leave only once its slot is derived after pruning.
- **A new constant, global or function relinks the functions after it.** The tables and the function layout are dense
  and ordered by first use, so one entry early in lowering order shifts the indices of later functions, which are
  relinked and encoded again, and the build asks every request of fresh tables (`HlLoweredTables` are extended only
  when nothing moves). This is the cost of output equal to a cold build: an index a cold build gives depends on
  everything before it, so no stable assignment for kept functions can match it, and the shifted functions' code does
  change. What can shrink is the cost per shifted function: patching the cached encoding at its index operands (a
  relocation list per encoded function) would skip the rewrite (`HlLink.rewrite`) and the encode, but HashLink's
  variable-length indices still force encoding a function whose operand widths change, and the validator and the debug
  sections read the rewritten `HlFunction`. Not done: it is a writer and encoding-cache change for a constant factor on
  one kind of edit.
- **A live patch leaves the lines of the functions it keeps.** A function whose declaration only moved is not patched, so
  the running module keeps the line table it loaded: a stack trace through it names the line the function had then, until
  the module reloads (the module written out is right). The patch would need a section that replaces the line table and opcode
  spans of a kept function, and the HashLink fork's loader (`hlpatch.c`) to swap `hl_function.debug` and its spans in place.
- **The inliner does not memoize functions in call cycles** whose inlining depends on the walk order; they are inlined
  again on every build.
- **The editor's queries of the program in a check's session** (references, rename, calls) make a full model of each of the
  program's own modules and index every typed body in it. An overlay moves the session's input revision; a model is kept
  across it while its text, typing and reads are unchanged, so with unsaved buffers such a query indexes again only the
  modules the buffers changed, retyped or moved a read of (and lexes again only those whose text changed). ADR 0003
  decision 9 has the go/no-go measurement.
- **Worker memory** after the reuse caches is tracked in TODO.md ("Session memory after the IR columns chain").
- **Whole-program work a body edit still repeats:** walking every function's snapshot anchors (`attachSourceSnapshots`,
  lock-free reads now), the stage driver's comparison of each input with the last run's after a stage that gives no change list
  (`IrStageChanges`: the prune, the dispatch entries placed among the functions, the passes whose `finish` drops functions or rewrites the program,
  the inline enum lowering, the runtime surface, the inliner), the output copy of each stage that rewrote the changed function,
  and most passes' `prepare`/`finish`.
  The program index's static field, native and C native tables are not kept: a body edit does not ask for them. TODO.md
  ("What a body edit still does over the whole program") has the measured breakdown.

## Decided against

- **Fusing the four binding walks of `BodyTyper.typeFunction`** (`ScopedEscapeChecker`, `LexicalStorageAnalysis`,
  `AssignedDeclarations`, `MapEscapeAnalysis`): they differ in traversal, not only in what they observe
  (`rejectDirect` walks sub-expressions itself; `MapEscapeAnalysis` does not report a collection receiver as a use). Fusing
  three of them would save about 1% of a cold build at the risk of changing escape decisions. Revisit when typing becomes
  passes on the query engine.
- **A minimum array capacity of 4 in the stock-Haxe-built worker:** 5% fewer allocations but no measurable build time.
  Revisit when the worker is built by Haxeon (ADR 0003 decision 12) and uses its own array policy.
