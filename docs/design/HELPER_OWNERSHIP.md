# Shared generated helpers: ownership by subject (design note)

Status: done. A shared helper's span and origin are its subject's, so the module it is emitted into, and whether a warm build keeps
it, depend on no requester and on no request order (ADR 0003 M4). Gated by `SharedHelperOwnershipMain` and the warm-edit sweep's
`helper-ownership-*` programs. One registry keeps its first requester on purpose: an enum's interface adapter (below).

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
(`SessionState.declarationOwners`), or the entry module for a helper of a type no declaration owns; an analysis without an entry
(`haxeon check` of a library, which types its roots alone) gives such a helper to its first root. `resolveFunctionModule` (and the
recovered-typing variant) asks it before following an origin as a function. A generic instance `Box<A>` belongs to `Box`'s
module; its body's dependence on `A` is the helper's reads (below), not its owner.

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

## Per-use helpers

An enum's interface adapter (`EnumInterfaceAdapter`) is a class made for the code that converts the enum value; its constructor and
methods are not shared providers and keep the requester's origin (`EnumInterfaceAdapterRequest.origin`), which `withOrigin` renames
for a copied output. Lambdas and iteration or function adapters are written in their function and go with it
(`ModuleFunctionEdges.writtenInOrigin`). Generic specializations still belong to the code that first asked for them; that is a
separate rule (`unitModule`).

## Compatibility

A helper's name does not change: it is its subject's (`HelperNames`). The module it is emitted into does, once, for every helper whose
first requester was not in its subject's module, which moves it in the module order. A session store written before holds helpers
made for their requesters; `QueryStoreFormat.VERSION` was raised with the change, so such a store is not read.

## Tests

- `SharedHelperOwnershipMain`: a struct's equality and hash (which asks for the hash of `Int`) and an enum's equality, asked for from
  two modules. Reached in either order (the second requester added to a build where only the first asks), the helpers have the same
  owners (the subject's module, the entry module for `Int`) and the module is byte for byte a fresh build's. The first requester
  edited, made to stop asking, asking again and removed: each warm build equals a fresh one and keeps every helper where it was.
  An editor's analysis of another entry asking for the same helpers, between an analysis and a compile of the entry, leaves the
  hash of `Int` in both entries' modules with its record naming the other's: the compile takes the entry's own copy
  (`ProgramUnits.holderOf`), is byte for byte a fresh build, and leaves the other entry's module as it was.
  Both with and without `--check-reuse`.
- The warm-edit sweep's `helper-ownership-struct-hash`, `-struct-equality`, `-enum-equality`, `-wire-codec` and
  `-generic-and-custom`, and `enum-generated-dependencies`: one module, two requesters typed in different orders.
