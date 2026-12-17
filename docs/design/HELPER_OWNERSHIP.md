# Shared generated helpers: ownership by subject (design note)

Status: done. A shared helper's span and origin are its subject's, so the module it is emitted into, and whether a warm build keeps
it, depend on no requester, on no request order and on no entry (ADR 0003 M4). Gated by `SharedHelperOwnershipMain` and the
warm-edit sweep's `helper-ownership-*` programs. An enum's interface adapter is its enum's too (below).

## Principle

A shared artifact's attributes are a function of its subject, never of its uses. Fresh and warm builds then agree by construction,
without a record of who asked.

A shared helper is a function one type's values share, however many functions need it: `ModuleFunctionEdges.shared`, a
`ProviderFunction` whose operation `ProviderOperations.sharedAcrossModules` lists (value and enum equality and their reflective
forms, enum and class creators, enum text, an enum's custom methods, hash, compare, wire and JSON codecs, `Flags` and raw-value enum
members). Its role names its subject: `ProviderFunction(type, operation)`.

## The failure this removed

`$hash$value$equality:<sha(T)>` is one function for a type `T`. Each request was recorded by name in the requesting unit's
`TypingOutput`, the outputs were merged in declaration order, and the first request won: its `origin` (the requesting function) and
`span` became the helper's. A fresh compiler sees the requesters in one order; a warm session, which types only the functions an
edit touched, sees a different set, so the same helper got a different origin, which decided its owning module, its typing
context, whether a warm build kept it (`keptHelper` accepted any origin the program still declared) and whether the prune kept it
on its own (`stillCalled` kept a helper whose origin stayed). Two requesters in two modules showed it: with the first one edited to
stop asking, a warm build kept the helpers in its module while a fresh build put them in the other's, and once it asked again the
warm and fresh modules differed; `--check-reuse` did not notice.

## Spans (done first, `ff7e29aac`)

`TypingSession.helperSpan(type, fallback)` gives the span a shared helper's body carries: the declaration of its nominal subject
(through `Nullable`), else the generated span of a structural type. Every generator uses it, or a span of the declaration (wire and
JSON codecs, `Flags` and raw-value members, an enum's custom methods typed from their source). A failure while generating (`E1025`,
a type that cannot be hashed) is still reported at the requester's span, which is the useful place: the requests keep the span of
the use that asked for that, and nothing else.

## Origins

**The rule.** `HelperRequests.subjectOrigin(type)` is `$helper-subject:<declaration>`: the declaration of `type` through `Nullable`,
the same rule as `helperSpan`, or `$helper-subject:` with no name for a structural or builtin type (an array, a map, an anonymous
structure, `Int`). Every generator gives the helpers it makes that origin, from the subject alone; the requests carry no origin
(`WireCodecRequest`, `EqualityRequest`, `EnumMethodRequest`, `MemberHelperRequest`), so nested requests made while generating, and
requests replayed into a copied output (`HelperRequests.withOrigin`), have none to pass on. `ModuleFunctionEdges.check` holds every
shared helper to its subject's origin under `--check-reuse`. An enum's custom `hash`, `compare` and `equals` are requested where a
call to them is emitted (`EnumConformanceMethods.request`), as every other shared helper is, so a kept helper that calls one names
a function some request made.

**Ownership.** `FrontendBuild.subjectModule` resolves the origin: the module that declares the subject
(`SessionState.declarationOwners`), or the shared helper module (below) for a helper of a type no declaration owns, whatever the
build's entry and roots (an analysis without an entry, `haxeon check` of a library, too). `resolveFunctionModule` (and the
recovered-typing variant) asks it before following an origin as a function. A generic instance `Box<A>` belongs to `Box`'s
module; its body's dependence on `A` is the helper's reads (below), not its owner. Under `--check-reuse`,
`ModuleFunctionEdges.check` holds every shared helper to the module `subjectModule` gives it.

**Typing context.** `TypingSession.enterHelperBody(helper, type, ownerless)` enters a body named after the helper, owned by the subject's
declaration (`ownerless` for none), with no substitutions: nothing of a requester's context (its name, its class, its generic
substitutions) reaches the helper. What helper bodies read from the context is per body (temporaries) or the subject's. What typing the body records is the
helper's own, under its name: the structures it meets, and the shapes its conversions open (ADR 0040). A class creator converts
`Dynamic` arguments to its constructor's parameters, so it opens a structure parameter's shape. Before, it was typed as
`runtime.ClassOf.create`, its requester, whose conversions open nothing. A shared helper the program no longer has opens nothing
(`ModuleUnits.collectOpenedStructures`).

**Invalidation.** A helper is a unit of its own: typing it records its reads (`TypingSession.typeHelper`, `beginHelperReads`), and
each requester records that it asked for it (`requestHelper` → `askHelper`). So the invalidation key is the query dependency, not a
hand-written list: a helper whose reads changed (a field it compares, a field's type in another module, a conformance) is
invalidated, which invalidates the requesters that read it, which ask again. `keptHelper` keeps the last build's helper while it is
retained (not selected, not invalidated, standalone) and its span is in the same parse; which code asks is no longer part of it.
Retention's estimate before typing (`FrontendTypingPhase.helpersMadeAgain`) finds the shared helpers a retyped function used
(`ModuleFunctionEdges.usedByTypedAgain`, directly or through other shared helpers) rather than through an origin chain, and the
cached retention filters those helpers' modules entry by entry. A unit whose IR read a lowering fact that changed
(`selectReleasedStaleUnits`) and is a shared helper is invalidated and its users are typed again, as it has no function to select.
Only units the build's program still has are typed again; a stale unit it dropped is invalidated alone. A program that stops
making held objects drops the creators, which closes the shapes they opened, and typing the constructors and methods they reached
again would put those units' structures back into the program.

**Keeping.** A shared helper stays exactly while something that stays uses it (`ModuleFunctionEdges.stillCalled`, the program-units
mark): there is no "made for" function to keep it on its own. A removed or edited requester therefore drops a helper only when no
other user is left, and moves it never.

**Warnings.** Warnings raised in a shared helper's body (an enum's custom method typed from source) are kept under the helper's own
name while its module holds it (`TypingWarnings.ownerKey`).

## The shared helper module

A type no declaration owns (`Int`, an array, a map, an anonymous structure, a function) has no module of its own, so its helpers
were given to the build's entry module, or to the first root of an analysis without one. A session that builds several entries
(an editor, a workspace, a test session) then held one copy of such a helper in each entry's module, and the helper's one unit
record named the module of whichever build typed it last. The program-units mark found the helper there and joined that other
entry's module to the build. The joined module's own units were then pruned, and typed again when its entry was next built.
`LspProtocolMain` saw 72 such joins, all for the hash of a builtin type. Two workarounds covered it: a library analysis gave the
helpers to its first root, and `ProgramUnits.holderOf` preferred the build's own copy to the record's.

These helpers now have one fixed owner, `SharedHelperModule`, a module named `$shared-helpers`. Every session state has it
(`SessionState`), and every build reaches it as a graph root (`FrontendGraphPhase`). So it takes part in the build as any module does,
with no case of its own: typing writes it through `writableState`, so a failed or discarded build rolls it back. Retention keeps its
units, the prune and the program-units mark keep the helpers some unit of the program uses, IR assembly collects them, and
`StoredModules` writes and restores it as one more module record. Its empty text always matches, so a restart restores it whole.
It holds nothing else. A helper of a type no declaration owns is made once per session, whichever entry first asks for it, and no
build joins another entry's module for it. `LspProtocolMain` makes no joins now. `holderOf` takes the record's module again.

It is not a source file. Its source is empty and its path (`<generated>/shared-helpers`) is under a directory no file can be in, so
no source root, manifest or file watch loads, replaces or removes it, and no import can name it. `ModuleState.isSourceFile` is false
for it, as for an editor's placeholder modules, and editor paths ask that rather than about placeholders: the LSP's diagnostics,
module lists, references, rename and body hydration skip it. So do the code identity table (`CodeIdentityTable.identities`), the
modules `haxeon doc` describes by default and the files a stored build result checks again (`BuildResults.record`). Its units are
generated functions with spans of their own, so nothing it holds reaches an editor's symbols.

## Per-use helpers

An enum's interface adapter (`EnumInterfaceAdapter`) is a class every conversion of the enum to the interface constructs by name. It
kept its first requester's origin once, so a warm build that typed that requester again without the conversion dropped the class
while other code still constructed it. Its constructor is now a shared provider of the enum (`ProviderOperation.EnumInterfaceAdapter`)
and its methods are made with the constructor; `WarmRebuildReuseMain` covers an edit of either converting function. Lambdas and iteration or function adapters are written in their function and go with it
(`ModuleFunctionEdges.writtenInOrigin`). Generic specializations still belong to the code that first asked for them; that is a
separate rule (`unitModule`).

## Compatibility

A helper's name does not change: it is its subject's (`HelperNames`). The module it is emitted into does, once, for every helper whose
first requester was not in its subject's module, which moves it in the module order. A session store written before holds helpers
made for their requesters; `QueryStoreFormat.VERSION` was raised with the change, so such a store is not read. It was raised again
when the helpers of types no declaration owns moved from the entry module to the shared helper module: a store written before holds
them in its entry modules' records, with unit records naming those modules, which a restart would restore there. The function order
of the output is by name, so neither move changes what a build writes.

## Tests

- `SharedHelperOwnershipMain`: a struct's equality and hash (which asks for the hash of `Int`) and an enum's equality, asked for from
  two modules. Reached in either order (the second requester added to a build where only the first asks), the helpers have the same
  owners (the subject's module, the shared helper module for `Int`) and the module is byte for byte a fresh build's. The first
  requester edited, made to stop asking, asking again and removed: each warm build equals a fresh one and keeps every helper where it
  was. An editor's analysis of another entry asking for the same helpers, between an analysis and a compile of the entry, leaves the
  hash of `Int` in the shared helper module alone: the compile joins no module, is byte for byte a fresh build, and leaves the other
  entry's module as it was. A session switching between the two entries, analysing and compiling each in turn, joins no module,
  never changes what the other entry's module holds, never types again a helper the first build made, types nothing again once both
  entries are built (each declares a module-level `main`, named after its module), and compiles each entry byte for byte as a fresh
  compiler does; restarted from its query store, it builds both entries so without typing anything.
  An analysis without an entry gives the hash of `Int` to the shared helper module, whichever root comes first. All of it with and
  without `--check-reuse`.
- The warm-edit sweep's `helper-ownership-struct-hash`, `-struct-equality`, `-enum-equality`, `-wire-codec` and
  `-generic-and-custom`, and `enum-generated-dependencies`: one module, two requesters typed in different orders.
