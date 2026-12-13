# Integer identities across the compiler

Status: proposed 2026-11-19. The id side of ADR 0003 M3 for the whole compiler. `IR_SYMBOLS.md` (callees in the IR) and
`COMPILER_DATA_LAYOUT.md` step 4 (interned types) are its first two families; this note covers the rest and orders the
migration. The query engine's keys (`QUERY_ENGINE.md`, "Keys are typed per kind and interned to dense ids") are these ids.

## Problem

String-keyed maps are the largest cost after the compiler's own code: about 16% of a cold self-compile's cycles, spread
over about 80 classes, none above 1.2%. Since strings cache their map hash (HashLink fork `36197c5`), what remains is the
lookup itself: a hash cell, an entry, the key's characters, each a likely cache miss. Faster maps cannot remove that; fewer
lookups can. A lookup by a dense id is an array read.

The hottest callers (profile of 2026-11-19, before the hash cache), by what they key on:

| Caller | Keyed by |
|---|---|
| `Scope.resolveLocal` (since scanned, `cbb753353`) | local name |
| `IrProgramIndex.isObjectSubtype`, `IrObjectTable.get` | object name |
| `TypingSession.closureWritableNames` (since skipped, `98ec81399`) | binding key `name@offset` |
| `SemanticAssembly.run`, `visibleTypeAliases` | qualified declaration name |
| `DeclarationIndex.resolveNamedType`, `AliasTable.get` | qualified or bare type name |
| `MemberAccess.classField`, `findMethods` | class name, then member name |
| `IrFunctionIndex.new`, `FrontendCompilation.publishFunctions` | function name |
| `IrBuilder.load`/`store`, `IrSsaVariables.variable` | local name |
| `LexicalStorageAnalysis.declared`, `FlowFacts.resolve` | binding key, binding id text |
| `HlSymbolTable.internString`, `HlLower.requireFunction` | string constant, function name |

## Families

Each family gets one kind of id, one interner and one owner. Two scopes exist:

- **Global** identities name the same thing in every build and every piece of IR that can meet in a process: functions,
  objects, declarations. They are interned in a process-wide table that only grows, under a lock, like `IrSymbol`
  (`IR_SYMBOLS.md`, decision 2). A name always denotes the same id, so sharing the table between compiles carries no state
  from one to another. The tables grow with the names a process has seen; a compile server's growth is reported with its
  resident memory.
- **Local** identities exist only within one function: CFG locals, bindings, SSA values, blocks, registers, labels. They
  are numbered densely by the stage that creates them, from 0 per function, and side tables about them are arrays reused
  across functions (`COMPILER_DATA_LAYOUT.md` steps 1 and 2).

| Family | Scope | Id | Made by | Today |
|---|---|---|---|---|
| Functions | global | `IrSymbol` | `IrSymbol.of` | calls and definitions carry it (`IrFunction.symbol`); stage tables are columns by `functionKey`; the reachability walks key by id; walk and prune results are name sets (below) |
| Objects (IR classes and records) | global | `IrSymbol` of the object's name | `IrSymbol.of` | by name, with by-id views (`IrProgramIndex.objectsById`) for callers holding a `SymbolId`; `IrType.Obj` names a class by text |
| Types | global | `IrTypeIds` id | `IrTypeIds.id` | bodies hold ids from one process-wide table; see "Types" below |
| Declarations (classes, enums, abstracts, typedefs) | global | `DeclarationId` | a process-wide interner of qualified paths | interned objects (step 1 below); tables still by qualified name |
| Members | per declaration | index into the declaration's member list | declaration indexing | by member name |
| Bindings (a local's declaration) | local | declaration number: the name's position, or a temporary's own | the parser, `TemporaryNumbers` | done (step 5 below) |
| Locals while IR is generated | local | the `TypedLocal` object | `Scope.define`, the generator | done (step 3 below) |
| SSA values, blocks, registers, labels | local | dense `Int` | their stages | done |

## Rules

1. **Ids never order output.** Global ids are given in the order a process first sees a name, so a server's differ from a
   one-shot compile's. Tables are indexed by id; anything written, listed or iterated for output goes in program order or
   is sorted by name.
2. **Text stays at the boundaries:** codecs and the IR state digest, HashLink's symbol and patch tables, diagnostics,
   debug output, and the names the generated program itself carries (reflection, class names). Each keeps reading the
   identity's name.
3. **Outputs hold ids, not names** (ADR 0003 decision 14), once a family has its id; a query's output then stays valid
   across builds as long as the id's name does.
4. **One family at a time, each byte-identical.** A family's payload type changes in one step, since it cannot be half
   changed; its consumers then move from maps to arrays one per change, each measured.
5. **Plain Haxe.** Ids are `Int`s or final classes holding one, so both builds of the compiler gain (ADR 0006 is not
   needed). Where a type wraps an id, it is an `abstract` over `Int` with inline accessors, so it costs nothing.

## Migration

Ordered by measured cost and by what each step unblocks. Every stage: the compiler compiling itself writes the same
bytes; allocation and main-thread instructions and cycles on the frozen input are in the commit; targeted tests for the
code touched; Wasm parity when a stage touches the typer or a pass the Wasm backends share.

1. **IR definitions by symbol id** (`IR_SYMBOLS.md` steps 3 and 4). `IrFunction` and `IrObject` carry their symbol; the
   program keeps functions and objects in arrays by id. Consumers move: `IrProgramIndex`, `IrObjectTable`,
   `IrFunctionIndex`, `HlLower.requireFunction`, `FrontendCompilation.publishFunctions`, the inliner, the reachability
   walks.
2. **Function-local names as numbers.** The IR generator reads and writes locals by name (`IrBuilder.load`,
   `store`), and `IrSsaVariables` numbers each name at its first use; the generator would pass the binding's number
   instead, so no local is looked up by name. `BindingWalker` numbers
   bindings per body, and `LexicalStorageAnalysis`, `BindingStoragePlan`, `FlowFacts` and the scope's binding ids key
   by that number; the `name@offset` text stays only where a diagnostic or a cell class name needs it.
3. **Declarations.** A `DeclarationId` interner over qualified paths; the typer's declaration tables (`classDecls` and
   its siblings, `DeclarationIndex`, `AliasTable`, `SemanticAssembly`'s visible sets) become arrays by id. Lookups that
   start from source text (a type name in an annotation) resolve the text to an id once, at the name's resolution.
4. **Members by index.** A declaration's members are a list, and `MemberAccess` finds a member by name once per call
   site, then holds its index.
5. **Type ids** for every consumer that has one, in the steps of "Types" below.
6. **`CompilerType` carrying ids.** `TInstance(kind, name, arguments)` carries a name today, which every typer stage
   hashes. Carrying a `DeclarationId` touches every type match in the typer; it is its own design step after 3, sequenced
   with the typer's move onto the query engine (`QUERY_ENGINE.md` step 3).

Stages 1 and 2 are independent and can go in either order; 3 comes before 4 and 6.

## Locals in the typed tree (step 2)

Measured 2026-12-07 on the frozen self-compile (allocation census, phase windows): the text that names locals costs
about 47 MiB of the 3.0 GB a cold compile allocates. Typing builds a binding id `$lN:name` per binding (7 MiB) and
declaration keys `name@offset` (resolution and `Scope.define`, 15 MiB); the front end's `LocalBindingChecker` builds keys
again (6 MiB); IR generation takes the ids apart for debug names (`DebugNames.sourceLocal`, `debugLocal`, 12 MiB) and
spells its own locals `$kind:n` (`internalName`, 6 MiB). Behind each, a map keyed by the text: `Scope`'s per-scope
tables, `FlowFacts`, `IrSsaVariables`' slots, the debug locals. Renumbering every binding id leaves the output
byte-identical, so the text is an identity only and reaches no output; the source name a debugger shows is the part after
the colon.

Name resolution already gives every local a binding (`BODY_RESOLUTION.md`, steps 4.1 to 4.4). What is left is that a
binding is still known by text once it leaves `Scope`. The end state: a local is a `TypedLocal`, one object per binding
with a dense number within its function and its source name, made by `Scope.define` (or, for a local IR generation adds,
by the generator); the typed tree's local forms (`TLocal`, `TVar`, `TDeclare`, `TAssign`, `TCaptured`, the captured
assignment and increment forms, the postfix forms, lambda captures, arguments, catches) carry it instead of a name.

1. **`TypedLocal`.** `Scope.define` makes one per binding; `LocalBinding` holds it, and its `id` text is the local's text
   until the tree no longer needs it.
2. **The tree carries `TypedLocal`.** Every local form changes payload in one step, about 350 sites in some 40 files, the
   typer's generated locals (`$diff:*`, held values, pattern temporaries) included: they are made from their scope like a
   source local. Byte-identical.
3. **IR generation by number.** `IrSsaVariables` maps a local's number to its variable in an array, numbering at first
   use as now, so variable ids do not move; debug names come from `TypedLocal`'s source name; `internalName` makes a
   `TypedLocal` without text. Byte-identical.
4. **`Scope` and `FlowFacts` by number.** Assignment, captures, cells and map-key sources by binding number; flow facts
   about a binding by its number, and facts about expression paths keyed by a path table over (binding, field names),
   so invalidating a binding's paths walks its entries instead of matching text prefixes. The `$lN:name` text goes.
5. **Declaration keys.** `name@offset` becomes a declaration number the parser gives, below ("Declaration keys
   (step 5)").

Each step: the self-compile byte-identical, allocation and main-thread instructions on the frozen input in the commit,
the targeted typer tests, and Wasm parity for steps 2 to 4 (they change what the typer hands every backend).

**Status.** Steps 1 and 2 landed (a2660bbe3), byte-identical. Of step 3, debug names now come from `TypedLocal`'s source
name and the shown-local test makes no string (6805a4789): the debug-name text is gone from the census and the cold compile
allocates 0.2 MB below where the track started. Measured then (allocation census and a 2 kHz sampling profile of the
frozen self-compile): the text left is the binding id (6.8 MiB) and declaration keys (7.3 MiB), 0.5% of 2.79 GiB; the
slot lookup by name in `IrSsaVariables.variable` is 0.07% of CPU, and `Scope.define`'s string work 0.07%. The rest of
step 3 (about 400 `load`/`store` sites by number) and steps 4 and 5 would buy well under 1% of time and about 14 MiB, so
they were not scheduled on cost alone; they were then taken up as the clean form of the code.

Step 3 landed (caaa4bb97): IR generation keys its locals by the `TypedLocal` object, `internalLocal` makes generated
locals without text, and phi types come from the local. Step 4 landed by object rather than by number, which the
`TypedLocal` already is: a function's cells, closure captures (`TypedCapture.local`), `Scope`'s tables, the scoped
locals and `ClosureEscapes`' tracked values are keyed by the local, and `LocalBinding` has no id. Flow facts are keyed by
`FlowPlace`, interned per function: a binding's value, or a place an expression reads (a local, a capture, a static
field, and fields, constant array indices and map entries below them); forgetting under a place, by region
(`FlowRegion`), by mentioned local and by field walks places instead of matching text. All byte-identical, the test
programs with identical diagnostics. Keying by the object made the typer's map copies go through `ObjectMap.copy`, which
now uses the VM's copy on HL; with it typing allocates less than before on the frozen self-compile.

Left: the `$lN:name` text is still each `TypedLocal`'s text, the IR value name the output carries; step 5 is open
(below). A
`Map` keyed by a class is still a wrapper class (`haxe.ds.ObjectMap`) around the VM's table, where string and integer
keys lower to the table directly, and on Wasm it searches its keys one by one, as Wasm references have no identity hash.
Lowering class keys like the others waits on that hash: ADR 0004's step R4 (maps, `identityHash` and the GC header
slot).

Step 2 left two gaps, now closed, which step 3 needs before it can key by the object:

- **One object per local.** Generated code made a fresh `TypedLocal` at each use and relied on the text matching, and
  every read of the receiver made its own (68k on the self-compile). The receiver is now one local for every function,
  `TypedLocal.RECEIVER`, as the keyword is: field initializers typed apart and spliced into a constructor read the same
  one. The generators make each local once; the wire codec, whose helpers name locals by text, asks a table per function
  (`localNamed`). No local is shared between two functions.
- **Declarations carry the local.** Arguments (`TypedArgument`), catches, loop and comprehension bindings, switch-pattern
  bindings and capture sources hold the `TypedLocal` their reads name, not text, as `TypedCapture.local` does since step 4.

Two locals may still share text when they are distinct: each field initializer is typed with a scope of its own, so two
initializers' `for (_ in …)` both bind `$l0:_` once spliced into the constructor. IR generation merges them by text today,
harmlessly as it types each declaration; by number they stay apart.

### Declaration keys (step 5)

A local declaration is known by `BindingWalker.key(name, span)`, the text `name@offset`, at about forty sites: the
parser's final locals, the front end's `LocalBindingChecker` and `ScopedEscapeChecker`, `MutableIterationAliases`,
`MapPrivacy`, `GenericInstantiation`, `DefaultArguments`, the statement and body typers, `Scope.define`. The text is
the only identity that survives what happens to a body before and during typing:

- **Copies.** Canonicalization and generic specialization (`AstFunctions.withArguments`) rebuild declaration nodes, so
  a node object is no identity; the span is kept, so the text is.
- **Several resolutions.** `BodyResolution` numbers declarations in source order, but a number means something only
  inside the resolution that made it, and one body is resolved several times: by `BodyTyper`, by
  `GenericInstantiation` (writes, and `MutableIterationAliases.ofFunction`), and by the fallbacks in `ClosureTyper` and
  `LoopFlow` for lambdas and loops the typer builds.
- **Shared offsets.** A comprehension's key and value start at the same offset, so the name is part of the key.

Replacing the text with the resolution's number therefore needs the resolutions to agree, and the front end's
checkers, which run before any resolution, keep text. The clean form gives the number where the declaration is made:

1. **One resolution per body.** `GenericInstantiation`, `MutableIterationAliases` and the typer-built lambdas and loops
   read the body's resolution instead of resolving again; a body the typer builds is resolved once, when it is built,
   and its resolution travels with it. Byte-identical, and it removes repeated walks whatever the keys are.
2. **Every declaration at its own position.** A source declaration's number is where its name starts: the parser
   records that position on every binding form (`nameSpan`, a loop's or comprehension's `keySpan` and `valueSpan`, an
   argument's, a catch's or a capture's span), no two names in a file start at the same offset, and it needs no counter,
   so it is the same in every build and on every thread. Copies and desugarings that declare the same binding again
   (a loop's key and value inside its lowering, an extractor's captures, a local inline function's parameters) pass
   that position on. A declaration the typer makes that declares no source binding (a wildcard's holder, a generated
   function's parameters, which today share one span and differ only by name) becomes a temporary (`TemporaryLocal`),
   numbered apart from source positions. Checked by a scratch build that fails when two declarations the text key told
   apart get one number, on the self-compile and every test program.
3. **Keys by number.** Every table keyed by `name@offset` keys by the declaration number, the front end's checkers
   included, since the number exists from parsing on. `BindingWalker.key` goes; where a name is needed (cell class
   names, diagnostics) it is read from the declaration. `DeclaredVariable` and `DeclaredAssignment` carry the number.

Measured with step 4: the key text is 7.3 MiB of the cold self-compile's allocation, under 1%, and its hashing a
fraction of a percent of time. The steps are taken as the clean form of the code, as steps 3 and 4 were; step 1 also
removes work the key text does not account for. Each step: self-compile byte-identical, the test programs with identical
diagnostics, the targeted typer tests, Wasm parity, allocation and instructions on the frozen input in the commit.

**Status.** Step 1 landed. A function's body is resolved as declared, before its default-argument prologue, as a lambda's
already was, with the prologue's writes added after; every copy of a function then shares its `AstBody`. A generic
function's resolution is kept for the typing session by that body (`SyntaxResolutions.ofFunction`) and read by each of
its specializations and by every instantiation, which resolved it again per call before; a function typed once keeps
none. The resolution no longer holds the function's own parameter types, which differ between copies: they are read
from the parameters of the copy being typed (`BodyResolution.declarationType`). The fallbacks for syntax the typer builds
(`ClosureTyper`, `LoopFlow`) stay: they resolve what no body's resolution covers, and almost never run.

Step 2 landed. The name's position is required on every binding form (`VarDeclaration`, `ScopedDeclaration`,
`UninitializedDeclaration`, a loop's and a comprehension's key and value, a catch), so no copy can lose it: the module
canonicalizer used to drop it. Every declaration is keyed at that position, the typer's lowerings of loops and
comprehensions re-declare their bindings at the source's, and the cleanup of a scoped local reads it there. A scratch
build that fails on two declarations at one position finds none on the self-compile and the test programs, apart from
temporaries. Byte-identical, with identical diagnostics.

Step 3 landed. A declaration's identity is an `Int`: a source declaration's is where its name is written, a
temporary's its own (`TemporaryLocal.declaration`), numbered by whatever makes it (`TemporaryNumbers`) as it is made, so
it is the same however often its syntax is resolved and in a warm build as in a cold one. The parser numbers a file's
temporaries, the typer a body's with its lambdas', in ranges apart below every source position; a forwarding
constructor's parameters, which share the class's span, are temporaries of their own (`ImplicitConstructors`): their
base's positions would move the constructor's debug positions into the base. A parameter of a function the typer built
is declared by its temporary (`BindingWalker.parameterIdentity`). Every table keyed by declaration keys by that number,
the front end's checkers included; `Scope` keeps one table, a temporary's binding found by its number, and the receiver
has an identity of its own; the check that the typer meets only the private-map uses `MapPrivacy` saw asks by the
map's identity and the use's position. `BindingWalker.key` and `nameOf` are gone: a cell's name is read from the declaration
(`BodyResolution.declarationNames`). Byte-identical; on the frozen self-compile 27 MiB less allocation (1.0%), 0.6% fewer
instructions and a 16 MB lower peak, beyond the key text: the per-temporary table and the hashing of text keys went too.

### Cold tables left by text

After step 5 a sweep of what still keys a function, a native or a local by text, done 2026-12-13. Moved, each
byte-identical on the self-compile:

- **The plain reachability walk** (`IrReachabilityWalk`, the plain HashLink build's walk and the Wasm builders'): its
  unreached functions, used set and native results are by symbol id and its pending list holds symbols; the edges a
  session keeps (`IrBodyEdges.names`) are `IrSymbol`s, still written to the query store as text, so the store's format
  is unchanged. `reachable` stays the result by name.
- **Native results** (`IrConstructed.nativeResults`) are by symbol id, so neither walk hashes a callee's name per call.
- **Natives that resize no array** (`IrLoopBounds.pureNativeCalls`) are by symbol id, which the loop proofs, HashLink's
  and HL/C's bounds proofs and the IR census probe per call; HL/C's unit digest still writes the names, sorted.
- **Provisional locals' settled values** (`FrameSettlement.values`, `TypedTypeMap`) are keyed by the `TypedLocal`.
- **The receiver** is told by `TypedLocal.RECEIVER`, not the text `this` (final fields, properties, parallel safety,
  W1004's scan).
- **`LostStructChanges` (W1004)** keys its candidate, excluded and liveness sets by `TypedLocal` instead of local text,
  reading `local.sourceName` for diagnostics and checking `TypedLocal.RECEIVER`.
- **Walk and prune results** by `SymbolId`: `IrWalkResult.reached`, `IrWalkResult.readGlobals` (with
  `IrWalkSummary.readGlobals` and `staticTypes`), `IrWalkResult.declarationOnly`, `IrWalkResult.calledNatives` /
  `IrPruneResult.calledNatives` / `IrProgram.reachedNatives`, `IrPruneResult.removed` / `stubbed`
  (`IrProgram.prunedFunctions` / `stubbedFunctions`), and `IrReachabilityWalk.reachable` (`IrReachability.functions`,
  `withGeneratedRuntimeRoots`, `prune`, `natives`) all key by `SymbolId` (`SymbolMap<Bool>`, serialized as sorted names
  with unchanged wire format), so `IrTypeAwareWalk`, `IrEntryPrune`, `IrPruneWatch`, `IrPipeline`, `IrObjectReflection`,
  `IrReachability`, `HlModuleAssembler`, and the Wasm module builders probe by symbol id directly.
- **Initializer trims** (`IrEntryPrune`): an initializer's summary (`IrInitializerSummary`: its pure stores, the statics it
  stores and its callees) holds `IrSymbol`s, so the unread-store probe asks the walk's `readGlobals` by symbol id; the
  emptied initializers and the call trim's targets are a `SymbolMap`. The summary is still written to the query store
  as text, so the store's format is unchanged; the facts a trim reads stay keyed by name.

Left, each for a reason:

- **Classes by name.** `IrType.Obj` carries the class's name, so tables of classes (the walks' created and instantiated
  sets, `IrProgramIndex.objectsByName` and its 38 callers, the escape reach) are asked by text; an id there costs an
  intern per question until IR types carry declaration ids ("Types", step 5's declaration side).
- **Declaration tables in the typer**: "Declarations in the typer" below. (The IDE's `SemanticIndex` keys locals by
  text for completion and references, outside the compile.)

## Declarations in the typer (steps 3 and 6)

Measured 2026-12-04 (the AOT compiler building `src`, sampled): string-keyed maps and string comparison are 19.3% of
on-CPU time; the semantic package's share is 5.1%, the typer's 3.9%. The largest single caller is
`DeclarationFacts.id`, 2.7%: every read a unit records looks its fact up by qualified name, once per aspect, after the
declaration table looked the same name up. Fixing either lookup alone does not pay: an interner in front of string
callers still hashes the name, and arrays indexed by a process-wide id grow with every name the process has seen.
Lookups go away only when the callers already hold an id.

`CompilerType` already carries `DeclarationId` (`TInstance`, `TAbstract`, `TTypeParameter`), but the type is
`abstract DeclarationId(String) from String to String`: a name with a type, converted implicitly both ways. The design
changes what it is, not where it travels.

1. **`DeclarationId` becomes an interned object**, as `IrSymbol` is: a final class with `name` and a dense `index`, one per
   qualified name, made by `DeclarationId.of(name)` under a lock and compared by identity. The implicit conversions go;
   name resolution makes the id, and text is read (`id.name`) only at the boundaries of rule 2: codecs, digests, type keys
   that are persisted, diagnostics. Without the conversions, stock Haxe rejects about 245 uses in 37 files on its first pass
   (`TypeRelations` 44, `DeclarationIndex` 35, `TypeRepresentation` 18, then the typer); each becomes an explicit `of` or
   `name`. The change is one step, byte-identical, with no table changed yet.
2. **Session tables by id, with memory bounded by the session.** A table about declarations keeps one `Array<Int>` from
   `index` to a dense row of its own, and its rows; it costs four bytes per name the process has seen and a row per
   declaration it holds, not a row per process name. `DeclarationFacts` keeps one row per name with its fact id per
   aspect, replacing its map per aspect; `DeclarationTable` owns its storage by id instead of wrapping the semantic
   program's maps, whose `withoutReads()` users move to the table's own iteration (in insertion order, as now).
3. **Callers ask by id.** `get`, `exists` and the reads take a `DeclarationId`; string entry points remain only where text
   arrives (a type annotation's name, a codec). A lookup is then array reads, and recording a read is one more.
4. **Members by index** (step 4) replace `DeclarationFacts.memberId`'s maps by owner and member name.

Each step: the compiler compiling itself writes the same bytes, allocation and main-thread instructions on the AOT
compiler in the commit, the driver with `--check-reuse`, and Wasm parity for the typer steps.

**Status.** Step 1 landed (a8bb4cdb6): byte-identical, instructions unchanged. Step 2 was then tried on its own, facts of the
declaration aspects in rows by `DeclarationId.index` with text callers interning their name first: byte-identical, but
main-thread instructions +3.5%, because each read from a text caller now takes the interner's lock and a lookup, where it
took one map lookup before. Tables by id pay only once their callers hold ids, so name resolution comes before step 2.

### Name resolution before tables by id

The profile says where the text comes from. The largest callers of `DeclarationFacts.id` hold no id: they hold an identifier
from the source. A name that is not a local is tried, on every reference, against the signatures, the externals, the
aliases (`staticReference`), the enum abstracts (`enumAbstractQualifier`), the classes and their statics
(`typeVariableExpression`, `typeNamedCall`); each try is a table lookup and a recorded read, itself a lookup of the
fact by name. The same identifier in the same unit repeats the whole chain.

1. **A unit resolves each name once.** Resolution of a non-local name is a function of the name and the unit's
   context (lexical owner, module, imports): `NameResolution` holds, for the unit being typed, the answer per name text,
   an enum whose cases carry ids (`Function(id)`, `External(name)`, `Type(kind, id)`, `Static(owner, member)`,
   `EnumAbstractValue(owner, value)`, `Unknown`). The first resolution records its reads, misses included (a name that
   is no class reads the class table's presence of that name, so declaring it later re-types the unit); a later
   resolution of the same name in the same unit records nothing new, because the unit already depends on those facts.
   It lives and dies with the unit, so it needs no invalidation of its own.
2. **Resolution makes the ids.** `DeclarationId.of` runs once per resolved name per unit, not per read; the typing code
   after it holds ids, and steps 2 and 3 of the list above then remove lookups instead of adding a lock.
3. **Then steps 2 to 4**, with the patch of the measured attempt as the starting point of step 2.

The order of the tries is today's order, written once in `NameResolution` instead of in each caller; a change of order
would be a language change and is not part of this work.

## Types

Status: steps 1 to 4 landed 2026-11-24; step 5's analysis side (provider subjects, walk and escape-reach roots, ABI global
types) 2026-12-12. This settles the "canonical IR types" question: types get ids, not interned values.

**What it is worth.** Sampled on the frozen input before step 1, the work done on an `IrType`'s structure (hashing and
probing `IrTypeMap`, `IrTypeIdentity.same` and `sameList`, the `TypeKey` and `HlSymbolTable.typeKey` texts) was 2.9% of a
cold compile, 3.0% of a signature edit and 3.0% of a body edit. Writing object field type names in `CanonicalIrCodec`
(another 2.9% of a body edit) is text a digest needs, which no identity removes. The callers were few: HashLink lowering
looking up each register's type twice (`HlSymbolTable.internType`, `HlRequestKeys`), the reachability edges building a
`TypeKey` text per value, `IrBodyBuilder` numbering the types of a function it encodes, and `IrWalkRecord` comparing the
type lists a kept walk was given.

**Representation: ids only.** The `IrType` enum stays the form code builds and matches; the identity is an `Int` from
`IrTypeIds`. Interned enum values cannot be the identity: in Haxeon a payload enum value has no reference identity (`==`
on one is declared value equality and needs `Equatable`, `__reference_equal` takes no enum, and inline enum lowering may
store a value unboxed), so equal canonical instances could not be told apart from equal copies. A class wrapper holding
an id and the shape would have identity but turns every match into `switch type.shape`: about 150 files and 600
construction sites, for at most the 3% above. With ids only, nothing that builds or matches a type changes. Bodies
already hold their types as ids (`IR_CORE_COLUMNS.md`), and the hot consumers read types from bodies, so they key by the
id they already have: an array read instead of a structural hash. A type that never enters a body keeps the structural
`IrTypeMap`, which stays for that.

**Construction.** Ids are given where a type enters a body, as today (`IrBodyBuilder`, a pass's `typeId`); no
construction site goes through a pool. The table keeps the instance it was first given and hands it back for the id, so
the types read from bodies are shared. That instance is the table's own: its parts are interned first and it is rebuilt
from their instances, its argument list a copy, so a caller that changes a list it passed cannot change a key, and a
type's parts have ids too.

**Lifetime and threads.** Before step 2 the session's inline cache owned the table every program body used
(`IrInlineCache.types`), and private builders made their own (`IrPassScratch`, `HlLowerScratch`, `HlcModule`, tests), so
an id meant something only with its table: a cache by id had to check the table, and bodies made with another table were
refused (`IrFunction.bodyIn`, `IrStage.checkTables`, `IrInliner.sameTypeIds`). Step 2 made the table process-wide, as
`IrSymbol` is: ids only grow and always denote the same type, interning takes a lock (the compile and census threads both
encode), and `type(id)` reads the id's array without one. A server then keeps ids across builds with nothing to translate. It
grows by one entry per distinct type the process has seen; an edit that renumbers lambdas adds new names and so new
types. Like `IrSymbol` it is never compacted, and its growth shows in the server's live data.

**Output independence.** Ids are given in the order types are first seen, which differs between a one-shot compile and a
server and changes with interning order, so rule 1 applies: ids index tables and never order output. What is written
stays derived from the structure: names and keys from `IrTypeIdentity.text` and `TypeKey`, persisted types through
`IrTypeCodec` (no codec writes a type id), runtime type discriminators from `IrTypeIdentity.id` (a hash of the text), and
HashLink type indices from `HlSymbolTable` in the order lowering asks, which is program order; a cache by id only
remembers an answer. The self-compile's bytes are the check for each step.

**Steps.** Each lands alone and keeps the self-compile byte-identical.

1. *Consumers of bodies key by the body's ids* (done): HashLink lowering keeps, per type id, a register type's HashLink
   index and request number (`HlLower.internTypeId`); the reachability edges deduplicate the types values mention by
   id instead of by `TypeKey` text. Three files. Body edit -2.2% and signature edit -2.3% main-thread instructions, cold
   allocation -2.2%, one-shot self-compile -0.66% instructions.
2. *One process-wide table* (done). `IrTypeIds` is static like `IrSymbol` and owns its instances; `IrBody.types`, the
   table parameters, the table checks and the private tables are gone, and `IrFunction.bodyIn(types)` is
   `encodedBody()`. 49 compiler files and 19 tests, most of them a parameter removed. Two changes from the plan, both
   for speed: reads are one array read, not `IrSymbol`'s chunks (an array that is replaced by a longer copy when full,
   under the lock; the second indirection of chunks cost 0.6% of a one-shot self-compile), and the types without parts
   have fixed first ids, so most lookups take neither the lock nor a hash. One-shot self-compile -0.08% instructions;
   no-op -0.6%, body edit -0.5%, signature edit -0.3% main-thread instructions; allocation and server live data
   unchanged (the session's table was already kept for the session).
3. *Server caches by id* (done). `HlSymbolTable.typeIndex` is an array by id, shared and copied with `typeIndices` in the
   table's copy-on-write groups, so a server's next build keeps it, and dropped by `renameTypes`; `HlRequestKeys.types`,
   `references` and `typeKeys` are arrays by id, and type requests name their type by id (`TypeOf`, `RefTo`), so step
   1's per-lowering arrays are gone; `IrSharedRuntimeCalls` keeps a call by its function type's id. Seven files. One
   change from the plan: `RuntimeAbi.writeKey` stays, since the types it writes are declarations' (object fields,
   signatures), which have no id, and finding one is a structural hash that costs what writing the text does; it moves
   with step 5. Body edit -1.3% and signature edit -0.2% main-thread instructions, allocation -0.3%.
4. *Kept records by id* (done). The escape reach's stores and logs, and `IrWalkRecord`'s given types, are id lists, so a
   kept walk compares integers; the callers of `closureEnvironment` and `mapContent` already held ids. In
   `IrTypeAwareWalk`, a walk summary's types are ids. `IrVerifyMemo` holds no types of its own: its answers are
   declarations (step 5), and what it compares by type is a kept function against the new one
   (`IrFunctionStateEquality`), whose bodies now compare their types, results and type operands as ids. Seven files.
   Main-thread instructions unchanged within noise (body edit +0.25%, signature edit +0.1%, no-op -0.3%): the escape
   reach's roots come from declarations (native signatures, reflected classes), so their ids are found by a structural
   hash per build, which costs about what the comparison did; that part moves with step 5.
5. *Declarations by id*, in two parts. The analysis side (done) is the three tables steps 3 and 4 left on text or a
   per-build hash:
   - *Provider subjects are types.* `IrFunctionKind.Provider` holds its subject as an `IrType`, not a `TypeKey`, and
     `IrFunction.provides` is a `Provides<IrType>`, so asking a function what it serves formats nothing (it formatted a
     `TypeKey` for every enum helper, value-array slot and tag adapter, on every call). `TypeKey` stays the text of a
     provider row (`IrProviders.row`) and of messages. `IrBodyCodec` writes the subject through the type table (version 8;
     query store version 34).
   - *The type-aware walk by id.* Its provider table is by operation and subject id, its created set is ids, its roots'
     types are ids (`IrWalkRoots.types`), and a walk summary keeps each typed operation as its provider operation and its
     type operand's id (`IrProviders.typedOpcodeOperation`, read from `IrBody.aux`): the walk matches rows to created
     types and typed operations as integers and writes a `demanded` row's text once per (operation, type). The result's
     `created` text set, which nothing read, is gone.
   - *Escape reach roots are ids.* The reaches take their root lists as type ids, so the roots callers already held as
     ids (the records' types) are no longer turned back into types and hashed again in `givenTypesOf`.
   - *`RuntimeAbi` global types by id.* Functions, objects, interfaces and enums already kept their texts across builds
     (per function, per declaration); the globals' type texts were written every build. The session's `RuntimeAbiTexts`
     keeps them by type id (`globalTypes`), which never goes stale, so a warm build writes none. `writeKey` stays as the
     writer of a text not seen before: the ABI's spelling of a type is output, compared and persisted.

   43 compiler files (most of them `Provider(TypeKey.of(t), ...)` becoming `Provider(t, ...)`) and 7 tests; the
   self-compile is byte-identical. perf-guard `--quick`, before and after on the same loaded machine: no-op -1.8%, body
   edit -0.02%, body edit per generated unit -0.25% main-thread instructions.

   The declaration side proper (`IrValue.type`, function results, object fields and native signatures carrying ids) is
   not done: it is the IR core's declaration form, made in most passes and every build. Only a profile that still shows
   hashing declaration types (the escape reach's native roots, the walk's created classes and enums) would justify it.

Separately from ids, the copies of type equality: `IrVerifier.sameType` is `IrTypeIdentity.same` (done; its callers keep
the name), and two bodies' types compare as ids (`IrFunctionStateEquality`, step 4). The others are different relations
and stay: `HlModuleAssembler.sameType` compares texts with lambda ordinals erased, and `Type.enumEq` compares a
`Function`'s argument lists by reference, so two equal function types built apart are unequal to it.

## What it does not change

The generated program, its symbol names, debug information and patches; the IR and symbol-state codecs' formats; how
diagnostics read. Structured identities for generated entities (ADR 0003 decision 5: a kind plus typed fields instead of
a `$generic:` name) are the other half of M3; they replace a family's name text behind the same id, so they can follow
each family without touching its consumers again.

## Open questions

- **Declaration renames in a session.** A renamed class gets a new id; the old one stays in the table, unused. Whether a
  server should ever compact its tables is a question for when growth is measured.
- **Thread safety.** The global interners take a lock, as `IrSymbol` does. Parsing on several threads (`--parse-threads`)
  interns names per thread already (`NameTable`); if declaration interning shows up under contention, it can take the
  same per-thread front.
