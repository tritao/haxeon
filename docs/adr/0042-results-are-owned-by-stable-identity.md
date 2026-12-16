# 42. Rebuild generic specializations from explicit requests

Date: 2026-12-15

## Status

Implemented for ordinary methods with closed representation types. See the [incremental compilation plan](../design/INCREMENTAL_COMPILATION_PLAN.md)
for rollout and deletion criteria. References below describe the prototype at `d8de3a453`.

## Implementation status

Warm and restarted builds can replay compatible implementation edits for ordinary methods with closed representation
types, including calls specialized for concrete iteration. The request travels with the unit's
recorded reads, so rollback and removal follow the same lifetime. After selected bodies merge,
the typer processes requests from retained callers in emitted-name order. A body already requested
by newly typed code is shared.

Query store version 62 introduced storage of eligible requests with their unit reads. The unit key supplies the
emitted name. The type codec resolves declarations by name in the new process. Loading checks
that the request still generates the recorded name. Older stores require a cold build.

If the source changed before reopening the store, the old body may already be gone when its
callers are checked. The assembly pass keeps the saved request and reads through that check.
Replay uses the same checks as a warm build. Unsupported declarations,
key-path constants, open types and structural types still use the caller fallback.

`RetentionDemand` now follows retained units’ requests and generated type references for both
the indexed and full-scan paths. The index tracks the module object and its unit table version.
With `--check-reuse`, a separate scan reads the IR and unit records again and computes the
reachable sets independently. The call check uses the origin signature and the position-independent
`OwnerBody` print. For explicit generic methods the latter covers written types, parameter writes
and iteration aliases. Inferred signatures retain the complete position-independent body. Any other
changed producer or caller input requires rechecking the caller. This is conservative when a changed
input would produce the same physical representation.

`GenericCallContractMain` compares emitted code with fresh builds, exercises inlining in both modes,
and checks that a changed dependency survives restart. The registry coalesces requests by emitted name.
No caller is selected to supply missing context. Unsupported calls use normal invalidation.

## Context

The first caller that requests a generic specialization supplies the typing context needed to build it.
When a source move changes the generated implementation, the prototype retypes an unchanged caller
to supply that context again. `DeclarationFacts.movedSpecialization` checks for the position-only
change. `reuseCaller` and the `requested` map in `SemanticAssembly` choose which caller does the work.
That couples producer scheduling to caller invalidation.

### Responsibilities in the original prototype

| Responsibility | Current owner | Code |
| --- | --- | --- |
| Validity of a typed unit | Recorded reads and transitive `latestChange` | `RecordedQueryKind.latestChange` (`RecordedQueryKind.hx`), `DeclarationFacts.firstChanged` (`DeclarationFacts.hx`) |
| Equality of a computed result | `put` keeps the change revision on an equal value and replaces the reads | `ComputedQueryKind.put` (`src/compiler/query/ComputedQueryKind.hx`) |
| Declaration prints and which positions each fact observes | `DeclarationPrints.body`, `printOrWalk`, `moved` | `src/compiler/semantic/DeclarationPrints.hx` |
| Function specialization request and body | `GenericInstantiation.makeCall`, `typeSpecializationBody` | `src/compiler/types/typing/GenericInstantiation.hx` |
| Reads a specialization records about its origin | `TypingSession.beginReads` (origin `Signature` + `Body`), `readOwnerBody` | `src/compiler/types/typing/TypingSession.hx` |
| Demand edge from a caller | `TypingSession.useSharedUnit` | `TypingSession.hx` |
| Retention of previous units | two traversals | `FrontendTypingPhase.retainedFromPrevious` (`src/compiler/compilation/FrontendTypingPhase.hx`) and `retainedFromPreviousCached` |
| Final selection for lowering and patching | changed-set selection | `FrontendIrAssemblyPhase.selectChangedFunctions` (`src/compiler/compilation/FrontendIrAssemblyPhase.hx`) |
| Persisted identity | `QueryKeyIdentity` and the store's identity table | [ADR 0025](0025-persisted-query-database.md) |
| Positional generated names on live patches | sibling renumbering check | `PositionalName` (`src/compiler/abi/PositionalName.hx`), `PatchPlanner.renumberedGroups` (`src/compiler/abi/PatchPlanner.hx`) |

### Inputs that really depend on position

`CanonicalDigest.PositionsCount` (`src/compiler/syntax/CanonicalDigest.hx`) already states, per print, which positions a
reader sees. The modes are `Ignored`, `Lines` and `Offsets`.

| Input | Positions | Why | Code |
| --- | --- | --- | --- |
| Generic function body (`Body`) | offsets | Generated bound-method and RPC lambdas can carry offsets in their names | `DeclarationPrints.hx`, `LambdaName.declared` (`src/compiler/semantic/LambdaName.hx`), called at `calls/FunctionValueCalls.hx`, `generators/RpcServiceTyping.hx` |
| Non-generic body (`Body`) | lines | Debug metadata of inlined or copied code names lines | `DeclarationPrints.hx` |
| Default arguments, in `Signature` | lines | Copied into callers with their positions | `DeclarationPrints.hx` |
| `PosInfos` arguments | file and line | `posInfosExpression` writes `fileName`/`lineNumber` literals into the caller's or the specialization's code | `BodyTyper.posInfosExpression` (`src/compiler/types/typing/BodyTyper.hx`), `GenericInstantiation.hx`, `calls/CallArguments.hx` |
| Field initializers (`Initializer`) | lines | Inlined or copied by readers | `DeclarationFacts.hx` |
| Copied default text (`Snapshot`) | the file's text | A unit that copied a default names the snapshot | `DeclarationFacts.hx` |
| Positional lambda names | sibling ordinal, place `path\|line\|offset` | Live alignment matches lambdas across edits | `PositionalName.place`, `abi/LambdaAlignment.hx` |
| IR row positions | relative to an anchor | Text moving above a declaration leaves them equal | `IrPosition.ofCoords` (`src/compiler/ir/IrPosition.hx`) |

Representation analysis can read the position-independent `OwnerBody` print.
This does not let the implementation discard positions observed by another consumer.

## Decision

1. **Identity.** Keep the registry’s emitted key based on origin, representation policies and physical
   type arguments. Capture owner, declaration identity, receiver, static or instance mode, substitutions
   and key-path constants as needed to replay a request. Resolve declarations and constraints in the
   current build. Check that callers sharing a key agree on code-generation inputs. Treat a conflict
   as a failed check and keep the conservative path until identity is unambiguous.
2. **Demand.** Start from live roots, including uses recorded by retained units. Rebuild each stale,
   reachable specialization from its own request. Mark a request pending before visiting dependencies
   to break recursion. Drain newly discovered requests in deterministic order. Drop unrooted cycles.
   Keep the full reachability traversal as an independent check of the indexed path.
3. **Validity.** Use recorded reads to establish currency. A missing request, unresolved identity
   or incomplete dependency set forces ordinary typing. A failed build publishes nothing.
4. **Observable change.** For an ordinary call compare the semantic signature and physical contract,
   including receiver, arguments, result, calling convention and layout requirements. Refresh reads on
   recomputation even if the answer is equal. Under `ComputedQueryKind.put`, an equal answer retains
   its change revision. Body-sensitive consumers such as inlining and constant evaluation continue
   to read the implementation or the analysis they use. Verify equality against full results in check mode.
5. **Storage.** Keep requests local during characterization. When restart replay needs them, use
   [ADR 0025](0025-persisted-query-database.md) and the store’s key identity codecs. Remap local
   identities, reject incompatible records and ensure a second unchanged restart writes no new segment.
   A request must never retain a caller stack or syntax body.

## Consequences

The producer must reconstruct both elaborated and argument-dependent bodies. An extra request costs
memory, so measure cold builds and long sessions before making it permanent. Keep specialized class
owners and other generated helpers on their current paths during this migration.

The caller-selection workaround has been removed. Keep its regression checks in
`SpecializationLifecycleMain` and `GenericCallContractMain`. Moving an ordinary method must not
retype callers solely for demand. Removing the first caller preserves remaining outputs and
removing the last root drops the specialization. Compare fresh, warm and restarted builds,
including changed dependencies and failed edits followed by retries. Check standalone symbols
with inlining disabled because inlining can eliminate their definitions.

## Related decisions

Follow [ADR 0003](0003-compiler-architecture.md) for shared dependency tracking and
[ADR 0005](0005-compilation-units.md) for roots. Preserve the lowering order in
[ADR 0036](0036-functions-lower-as-they-are-typed.md) and the body lifetime in
[ADR 0038](0038-a-function-body-has-one-owner.md).
