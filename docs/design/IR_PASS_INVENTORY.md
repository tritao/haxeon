# IR pass inventory and pass interface (ADR 0003, M2)

Status: the pass order is in one place (`compiler.ir.pipeline.IrPipeline`), and the passes are in subpackages by layer
and family (`compiler.ir.passes.*`). The per-function interface exists as `IrFunctionPass` (summarize, prepare, transform
through `IrFactReader`, finish), driven on the query engine (`IrFunctionStages.run`, QUERY_ENGINE.md), with eight passes on it: constant branches, the enum and value dynamic dispatch, enum tag
lowering, override bridges, value interface boxes, typed interface dispatch and checked dynamic casts. What a warm build
reuses today is in [`WARM_REBUILD_REUSE.md`](WARM_REBUILD_REUSE.md). This document adds the measured edit-build cost per
pass and the order. Out of scope: the Wasm builders' own internal passes (ADR 0004 moves the runtime library code, so
they will change first).

## Internal marker migration (a1)

These unchecked families encode compiler meaning in names today. Each family must move its producers and consumers together;
the boxes are checked only when the string representation and its parser are gone. Ordinary source names and diagnostic
interpolation are not markers.

- [x] Closure adapter and cast signature hashes: linear Wasm uses planned signature IDs for linkage, and the verifier reads
  declared adapter, cast and varargs kinds and their semantic types instead of parsing hashes from names.
- [x] Function origins and scalar ABI eligibility: typing and generated IR functions declare their roles, and one shared
  predicate selects the shared and Wasm ABIs, including their distinct nullable-scalar and closure-restoration boundaries.
- [x] Value-array slot markers: opaque linkage IDs identify helpers, while declared operations carry the element type,
  slot, path, carrier status and optional-check operands; the verifier and IR codec use those declarations.
- [x] Other value-array element, factory, bridge and place-method names (`$value-array:`): each helper declares its operation as a
  provider of its element (`ProviderOperation.ValueArrayGet` and the other element boundaries, their optional-components forms,
  place read/write, place method, allocate/retype and the Dynamic bridge's read, write and accepts), and the verifier checks each
  operation's signature against that element (as declared, or as Wasm's Dynamic erasure rewrites it). The scalar lowering, the scalar
  ABI and the inline-enum descriptor check read those declarations; the names are opaque linkage, and only the target-free check still
  tests the namespace, to keep generated IR out of it. The natives the rewrite declares are recognized by their runtime symbol. The
  Wasm GC builders' own `$value-array:runtime:` and `:scalar:` functions are Wasm module functions, in the Wasm GC family below.
- [x] Scalar word and lane pack/unpack, lane runtime/storage and HL scalar references (`$word:`, `$lane:`, `$lane-runtime:`,
  `$lane-storage:`, `$hl:` frame storage, which replaced `$hl:scalar-*`); receiver and reference checks. The calls no function
  implements are intrinsics: the symbol of each declares its `IrIntrinsic` (receiver check, reference identity, word pack/unpack,
  lane reference pack/unpack, result area, area store/load, frame bytes), classified once by exact name in `IrSymbol`, and the
  verifier, HashLink and HL/C lowering, Wasm lowering, the interpreter and the allocation and opportunity reports switch on it;
  `--verify-ir` checks each intrinsic's signature. Each lane runtime function declares `ValueLaneRuntime(role)`
  (`IrValueLaneRole`) and each lane storage native is found by its runtime symbol (`IrLaneStorageOperation`); the Wasm
  storage builders and the native runtime's C generator read those, and the verifier checks both against their role's or operation's
  signature. Names are linkage only. Left: passes that compare a receiver check's or result area's symbol id, which reads no
  meaning from the name, and the four `readsValueArray` lists (`IrLicm` among them), which still match the word transports by
  name with the `__value_array_` natives.
- [x] HashLink scalar closure helpers (`$scalar-closure:`): each helper declares `ScalarClosure(type, role)`, the logical
  closure type and what it does for it (signature check, erase, restore, erased call, restored call), and the verifier checks
  each role's signature against it. The receiver-query natives keep an opaque name per closure type; HashLink lowering and the
  interpreter recognize them by their runtime symbol (`IrScalarClosures.RECEIVER_QUERY`), as the Wasm builders do.
- [ ] Scalar arguments (including the restored call's `IrScalarArguments.PREFIX` name) and Wasm scalar return, result, rethrow,
  function and closure-restore markers. Deferred: do when this code is next touched.
- [x] Enum box/view/unbox/tag markers: typed operations carry the enum or tag type; checked adapter roles carry the
  tag type and direction, and opaque linkage IDs replace the encoded descriptors. Array bridges request their tag
  adapters when they are created.
- [x] Enum Dynamic test and equality/reflection helpers and inline enum case helpers: each declares what it is by kind, the
  enum Dynamic box or view (`EnumDynamicBox(type, view)`, which answers the type-aware walk's `BoxDynamic`/`ViewDynamic`
  request), type test (`EnumDynamicTest(type, exact)`) and equality dispatcher (`EnumDynamicEquality(reflective)`) of
  `IrEnumDynamicDispatch`, and an inline enum's construction, payload read, null value, case index and null test
  (`InlineEnumCase(type, role)`, `IrInlineEnumCaseRole`; one function names them, `IrInlineEnumCaseAccess.helperName`). The
  verifier's and the inline-enum eligibility's descriptor checks find the type tests and dispatchers by kind, not by the
  `$enum-dynamic-test:` prefix or the dispatcher names; `--verify-ir` checks each kind's signature against its enum (and the
  unbox's), as declared or as Wasm's Dynamic erasure, the closed enum tag ABI or the inline storage rewrites it. Names are
  linkage only. Left: the enum specialization marker (`$enum-specialization:` in a specialized enum's name, which
  `EnumRuntimeType.declaration` splits in `IrEnumRuntimeSpecializations`, the type tests' candidates and the inline enum
  eligibility) needs the IR enum to carry the declaration it specializes, which the typer must give it; the request names
  (a call of `$enum-dynamic-box:`/`view:` names its helper by the encoded type before it exists, typed code calls
  `$enum-dynamic-reflect` by name, and `IrEnumTagLowering.crossesEnumBoundary` recognizes calls of tag adapters and inline enum
  escapes by name) need a typed operation or a declared callee, as the value Dynamic family's do; the inline enum value
  records (`$inline-enum:` objects) are recognized by name, as an object has no declaration; and the payload text helpers
  (`$enum-payload-*`) stay `GeneratedHelper`, since their producer calls them by the names it gave them.
- [x] Value dynamic and interface box/unbox/type-test, typed interface dispatch, checked cast and generic erasure helpers: each
  declares its operation as a provider of its subject (`CheckedCast`, `InterfaceUnbox`, `InterfaceCast`, `InterfaceTypeTest`,
  `InterfaceBox`, `TypedDispatchEntry`, the typed dispatcher's `DynamicDispatch`, `GenericErased`, `GenericTypeTest`), and the
  verifier checks each operation's signature against it (as declared, or as Wasm's Dynamic erasure or the closed enum tag ABI
  rewrites it). The value Dynamic equality finds each struct's equality by its declared `Equals`, not by the `$value$equality:`
  name, and orders its arms by type; the value-array rewrite recognizes the checked cast or interface unbox after a checked removal
  by its declaration.
- [ ] The request names and box objects of that family. `$typed-dispatch:`, `$generic-erased:` and `$generic-type-test:` are
  requests: a call names a helper a later stage makes, which reads the contract and method, or the owner and member, back from the
  name. They need a call that names a helper by its declaration (a declared callee the body codec writes) or a typed operation. The
  typed dispatch tables (`HlTypedMethodTables`, `WasmTypedInterfaceTables`) and the inliner read declarations, also of copies
  in another ABI (below). Value interface box objects are recognized by `$value-interface-box:`: an object has no declaration to
  carry it, and passes rebuild objects from literals. Deferred: do when this code is next touched.
- [x] Copies in another ABI carry their original's declaration: `ScalarArguments(original, declaration)` (`IrScalarArguments`,
  also the receiver-keeping copy, and `WasmScalarAbi`'s scalar functions) and `OptionalScalar(original, declaration)`;
  `IrFunction.declarationOf` reads what a copy stands for and `copyPath` how it was copied. A typed entry's `TypedDispatchEntry`
  names its dispatcher, so the typed method tables pair each entry with the dispatcher copied the same way, and the inliner, the
  HashLink natives and the inline enum check read declarations, not names. A fresh-arguments clone declares
  `FreshArguments(original)` and stands for nothing. The verifier checks each copy against its original.
- [x] Optional field/value/scalar and nullable scalar helpers, and the nullable scalar flow's call boundary: each declares what it
  is by kind. An optional field's accessors, place readers and writers and the value methods run on a place declare
  `OptionalField(owner, field, path, role)` (`IrOptionalFieldRole`: the field read or written whole, a place read, unwrapped or
  as declared, a place written, a place method), a nullable scalar's require, equality, make, payload and width normalizer
  declare `NullableScalar(scalar, role)` (`IrNullableScalarRole`), in place of providers detailed by the helper's own name; the
  optional value's copy, box and unbox keep their `OptionalCopy`/`OptionalBox`/`OptionalUnbox` provider; a nullable scalar
  specialization of a function already in the scalar call ABI declares `NullableScalarArguments(true)` in place of
  `GeneratedHelper`. The flows read these, not names: the nullable scalar flow builds each helper from its requested role (its
  choice keeps the role with the name) and tells its own specializations and field helpers from candidates by kind, and the
  optional scalar flow its clones (`OptionalScalar`); a call of a split field's make or payload helper is the call of the
  scalar's helper, by symbol. `--verify-ir` checks each declaration's signature: the optional value's against its value class
  and components wrapper, the nullable scalar's against its scalar (a normalizer's width against the integer), and an optional
  field's against its owner, whose declarations the storage stage makes physical as it makes the helpers, so a place is
  optional exactly where the owner keeps a flag slot for it; a type matches as declared or as Wasm's Dynamic erasure rewrites
  it. Names are linkage only. Left: the request names, which name a helper before it exists and are parsed for what it is
  for: the optional value's `$optional-value:copy:`/`box:`/`unbox:` (`IrOptionalHelpers.scan` reads the value class back),
  the generator's place operations (`$optional-place:`, which `IrOptionalFieldPlaces` resolves) and the storage's copy and
  method requests (`$optional-place:copy:`, `$optional-field:method:`, which the type-aware walk reads too) need a typed
  operation or a declared callee, as the other request names do; the components wrappers (`$optional-components:`) and
  result pairs (`$nullable-scalar:result:`) are recognized by name, as an object has no declaration; the target-free check's
  namespace tests read no meaning from the names. An optional field helper's check reads optionality, not the value class,
  from the physical slots: checking the class at a place needs the logical field types the storage stage drops.
- [ ] Typing-generated flags, raw-value enum, equality/hash, wire/JSON, key-path and receiver-readonly markers; runtime
  type dependencies and fresh-constructor markers where consumed as compiler metadata. Deferred: do when this code is next touched.
- [ ] Wasm GC holder/place and lane-storage markers, and backend-generated array accessors and runtime names that are parsed.
  Deferred: do when this code is next touched.

Canonical IR serialization must change version with the typed representation. Generated symbols may still need unique
linkage names, but compiler decisions must use declared data rather than recover meaning from those names.

The slot migration's self-hosted compiler has SHA-256
`12df28aa6ac2103d009ffa69c4f7efc69f64e12806e17ba6a43279c9f9564a2c`, compared with
`8dfd1ea68c163cb035fb6acfda615772a01038e7ab4ea0bc7e7d864e482c66e3` before the migration.
The compiler changes are the typed operations, their verifier and codec, shifted helper-class field/method indexes,
and generated enum equality for the new role and operation enum. Nine generated slot functions are renamed; their
instruction bodies match. In `struct-array-places`, 11 caller bodies change only slot-call names, and the 31 old and
31 new slot helper bodies match as a multiset. Source snapshots and source-derived debug sections change with the code.

Before rebasing onto upstream's enum-size batch, the enum migration's self-hosted compiler had SHA-256
`d91a7ed8ae62a2276c9b0184b2b0a2fae23ad57b25e323c7f80a4ecc36e53bc1`, compared with the slot migration above. This is the pre-rebase comparison.
After matching the old and new helper symbols by their declared signatures, 6,793 normalized function bodies are
identical. Of the changed functions, 321 differ only in 1,683 method-table indexes: 1,056 calls on `IrBuilder`, 623 on
`CfgBuilder`, and four on `WasmGcContext` move by one when their new methods are added. Four codec functions change
their version constants. The remaining 51 functions implement or consume the new operations and roles, generate or
verify their helpers, or reflect the added payload-free typing roles; enum Dynamic dispatch and its type-test helper
visit the same descriptors in type order instead of hash order. Fourteen old function signatures disappear and 19 new
ones appear, including the removed name encoders, new typed builders and adapter request, and functions whose signatures
carry the new data. Adapter ID planning preserves existing roles when new enum specializations appear and avoids occupied
symbols. The string/type/global/function/constant tables change by +59/+13/+30/+5/+25 entries respectively; integer,
float and native counts are unchanged. Function identity, opcode span and source snapshot sections change from
1,079,960/23,437,284/5,337,080 bytes to 1,078,070/23,484,210/5,348,579 bytes respectively, reflecting renamed helpers,
changed instructions and the edited compiler sources.

The scalar closure migration changes no output. Compiled with `--verify-ir` by the compiler before and after it, the
compiler's sources before the migration give the same bytes (SHA-256
`054eae41a76fefe717519dd1c4114e15b0205749015af302e2bf6c733f77bb90`), and so do its sources after it
(`87c9da0ed2493b6b2a5a3e126c71fbe4f0e0343d4703ff74f4c01df8a35533e1`); so do the `scalar-closure-*` and
`sized-scalar-closure-results` fixtures. Helper names, objects and natives are unchanged; the declarations live in the function
kinds, which the IR body codec writes (version 9, canonical IR version 29, query store version 35).

## Roadmap and ownership (2026-11-11)

One list for the marker migration above and the work of ADR 0003 section 13. Owner is the driver; branch is where the work is
committed; status is `done`, `active` or `queued`. The declaration model it rests on landed with the merge of `a1-internals` into
`warm-rebuild-reuse`: one declaration per function (`IrFunction.kind`; a function that serves an operation on a type is
`Provider(subject, operation)`), `provides` as a read-only view of it, one `withBlocks`, one scalar-ABI predicate
(`IrScalarAbiEligibility`), and typed operations in instructions instead of request records or name-encoded calls.

| Item | Owner | Branch | Status |
| --- | --- | --- | --- |
| Closure adapter and cast signatures; function origins and scalar-ABI roles; value-array slot declarations; enum box, view, unbox and tag operations | a1 (Codex, driver dev-18) | `a1-internals` | done (checked above) |
| The deferred marker families in the checklist above: scalar word/lane and HL scalar references, scalar arguments and Wasm scalar markers (scalar closures and value-array names done), the enum specialization marker and the enum request names (enum test, equality and inline enum helpers done), the value dynamic/interface/typed-dispatch/generic-erasure request names and box objects (their helpers done), the optional request names, components wrappers and result pairs (the optional and nullable scalar helpers done); plus the typing-generated and Wasm GC families | a1 | `a1-internals` | queued, each family when its code is next touched |
| The runtime-array native registry (value-array names done) | a1 | `a1-internals` | queued |
| Enum-pass consolidation: a phase-order document first (reviewed by dev-71 before code), adapter escapes expressed as typed operations | a1 | `a1-internals` | active: phase-order proposal for dev-71 review |
| Typed dynamic sites: producer and backend boundary proposal | a1 | `a1-internals` | active (claimed 2026-11-12) |
| Wasm GC closure adapters as IR | a1 | `a1-enum-producer` | active (claimed 2026-11-12) |
| Value-constructor destination through the scalar ABI: design note for dev-71 review | a1 | `a1-value-constructor-design` | active (claimed 2026-11-13) |
| Documentation cleanup into `docs/history/` | a1 | `a1-internals` | done (2026-11-12) |
| §13 reachability walk over declared providers, pruning before the passes, one frontend pass | dev-c5 | `warm-rebuild-reuse` | queued; waits on the §13 design decisions |
| Warm-rebuild correctness: the edit sweep, the shared-helper origin (`docs/design/HELPER_OWNERSHIP.md`, done) | dev-c5 | `warm-rebuild-reuse` | active |
| Engine core (ADR 0003 M4a, [QUERY_ENGINE.md](QUERY_ENGINE.md)), then the M2 framework on it and the (a) ports of step 2 | haxeon-e4 | `main` | active (claimed 2026-11-18, reordered 2026-11-19) |
| Cold-build performance and the measure and gate scripts (`scripts/perf-guard.py`, `scripts/test.sh --gate`) | dev-c5 | `warm-rebuild-reuse` | active |
| The provider model itself (`IrFunctionKind`, `ProviderOperation`, the provider table and its checks); a1 adds families to it, changes to the model go through dev-c5 | dev-c5 | `warm-rebuild-reuse` | active |
| HashLink allocator refill path: word-at-a-time scan of the mark bitmap in `flush_free_list` (fixed-class pages), then the TLAB run size; both measured with cold builds of the app (`scripts/measure-cold.sh`, since removed) | dev-c5 | `haxeon/flush-word-scan` in `vendor/hashlink` (off 875bc1d25) | active (claimed 2026-11-11) |
| ADR 0003 section 13 step 3: design note for the type-aware reachability walk over typed operations and provider kinds (reviewed by dev-71 before code) | dev-c5 | `warm-rebuild-reuse` | written: `docs/design/REACHABILITY_WALK.md`, awaiting dev-71 review |
| The text of ADR 0003 section 13 | dev-71 | `adr-compiler-architecture` | follows the model above |

Rules both drivers follow:

- Claim an item before starting it: a committed line in this table changing its status to `active` with the driver's name.
- Merge `main` into the working branch daily.
- Push only at green gates (`scripts/test.sh MODE --gate`; the summary file it writes is what a report quotes).
- Message the other driver before touching an area they own.

## Outer gate control evidence

The outer app comparison had three matching control failures: the cosmetic-thread material rebuild, CAD collision
bounds and panel-flows inspection-camera label. The rebased editor and Web comparisons retained identical normalized
functions; the exact allocation windows matched. One-shot typing and memory measurements were noisy under concurrent
builds.

On outer `8ced7e09a`, the app suite also stopped at `Worker document tests failed: schema v17 is unsupported;
expected v18`. The same message occurs with the unchanged `124b72aa0` control compiler in the same outer worktree;
the candidate and control logs are `q3-outer-logs/app-tests.log` and `q3-outer-logs/control-app-tests.log` under
`/media/joao/DATA1/haxeon-a1-gates/`. The remaining outer gates were run separately: retention and budgets encountered
the previously recorded `Inspection camera ignored its view label` baseline, and the headless-only check passed.
On the updated outer base `60d9d4c36`, the app suite passes, including with its test temporary directory under
`TMPDIR`; retention and budgets still report the inspection-camera baseline, and headless-only passes. The logs are
under `/media/joao/DATA1/haxeon-a1-gates/q3-outer-60d-logs/`.

## Measurement

### Typer stabilization worklist (2026-11-16)

On compiler `17a459977`, a temporary probe timed the initial runtime-type drain and the first and subsequent passes of
`ProgramTyper`'s request-stabilization loop. Three cold compiler self-build pairs used Haxeon-built control and probe compilers,
the measurement and heavy-build locks, and the a1 heavy marker. Pair-start loads were 2.86, 2.43 and 2.81; process snapshots
showed no other active build at those starts (other processes were not monitored continuously). Outputs were byte-identical.
Control/probe median wall times were 12.07/12.08 s, peak RSS 1,411,512/1,412,344 KiB, and typing time 2,087/2,102 ms.
The probe reported three passes in each run: first passes took 14.08–14.18 ms, and subsequent passes 9.97–10.49 ms
(median 10.39 ms, 0.49% of median probe typing time). Subsequent-pass time includes useful newly requested generation, so it
is an upper bound on the work a worklist might avoid. The paired results show no measurable probe perturbation at this resolution.

An editor measurement could not be completed on the available outer revisions. In a disposable outer checkout, the existing
one-line `HttpHeader` to `NativeHttpHeader` port was applied solely for this measurement; no outer branch was changed. Outer
main `e1766d192` then failed with `app/BimModelEditor.hx:150:5: E1026` on `Button.selected`. The Button-port revision
`5f40717a4` instead failed with `app/EditorPerspectiveViewport.hx:2040:22: E1005`: the null check on `sensor.reading` no longer
holds after a possible mutation. The newer outer revision `d428464e3` requires the unpublished `haxeon.ui.core.RootInputs`
API and failed with `E2001`. No editor timing is claimed. Raw timings and diagnostics are in
`/home/joao/dev/materia-cache/haxeon-a1-gates/typer-final/results/`.

**Decision:** skip the typer worklist for now: the measured subsequent-pass upper bound is well below the approximately 10%
threshold. This decision is based on the self-build alone under the approved editor-build fallback; revisit if a compatible
editor measurement or later profiling shows a material cost. The measurements do not isolate the cost of any temporary
structure, so they do not justify removing scaffolding.

App edit build (one-line edit in `src/Main.hx` of the app, after a cold build and two no-op builds in the same worker), pre-merge
tree `0405feb5` (the merge changed the app's API, so the app does not build on it). A temporary probe sampled the allocation counter
between pass boundaries (object counts, not time; the probe was removed). Raw rows: `/media/joao/DATA1/warm-prof/passalloc-keep.txt`.
The IR-assembly phase of that build allocates 123.1M objects (216.5M in the cold build).

**Finding 1: apart from the inliner and the verifier, every pass allocates exactly as much in the edit build as in the cold build.**
The two builds differ in 625 retyped functions out of about 34 000, and no pass notices. Together these passes are 87.5M of the
123.1M (71%). The inliner and the verifier already memoize (91.3M to 31.2M and 32.8M to 4.2M).

**Finding 2: a floor of about 3.4M objects per pass.** `EnumDynamicDispatch`, `ValueDynamicDispatch`, `ValueInterfaceBoxes`,
`TypedInterfaceDispatch` and `CheckedDynamicCasts` allocate 3.38M to 3.49M each although they change a handful of functions. That is
17.1M (14% of the build) for five passes that do nothing in the edit case. The likely cause is a per-pass walk of every instruction
with a temporary per instruction plus a name map of all functions (`IrCheckedDynamicCasts.rewrite` builds `known` from every
function name); I have not profiled it. If it is one shared helper (instruction iteration), fixing it is a day of work and removes
most of those 17M before any pass is ported.

## Edit time on the compiler's own sources (2026-11-18)

A Haxeon-built compile server (release) compiling the compiler: cold 19.2 s, no-op 1.3 s (IR and module reused), a one-string edit
in `Lexer.hx` 6.7 to 7.3 s with 5 functions retyped. CPU samples of that edit: the assembly stages take 40%, the target stages 26%,
the HashLink backend 18% (already incremental), typing 5%. The passes rerun over all ~8,200 functions; per stage, in seconds:

| stage | s | stage | s | stage | s |
|---|---|---|---|---|---|
| inlineEnums | 0.58 | entryPrune | 0.23 | enumSpecializations | 0.13 |
| verifier | 0.30 | enumDynamicDispatch | 0.20 | genericOwnerErasure | 0.12 |
| runtimeSurface | 0.29 | closedEnumTagAbi | 0.19 | assemblyEnumTagEscapes | 0.12 |
| valueArrayRewrite | 0.28 | enumTagLowering | 0.18 | enumTagEscapes | 0.09 |
| inliner | 0.25 | scalarArguments | 0.18 | valueDynamicDispatch | 0.08 |
| dispatchWalk | 0.25 | nullableScalarFlow | 0.14 | valuePhiScalarization | 0.08 |
| | | scalarClosures | 0.14 | the rest | under 0.08 each |

No stage dominates, so the gain comes from the framework applied to many passes, not from one port: an edit should rerun each
pass on the changed functions and the cone its summary reaches, and reuse the rest. The first no-op after a cold build also
reran everything, because a warm build lists one fewer anonymous type (`reused: none (environment: reflectable
-$anon:{bytes:Bytes,tag:Int})`); that is a typer fix, handed to its owner.

## Classes

- **(a) local**: the rewrite of a function reads only that function (and the target profile). A cached result is valid while the
  function object is the same.
- **(b) local plus a summary**: the rewrite reads the function and a small program summary computed from per-function
  contributions and the object/interface/enum tables. Generators of helper functions belong here: the helper set is a function of
  the summary.
- **(c) global**: the rewrite needs other functions' bodies, or the summary is a fixpoint over a call-dependency graph.

`IrInlineEnumRequests` is transitional: delete it together with the whole-program enum rescans when enum operations are
resolved at the reviewed backend boundaries in [the phase-order plan](ENUM_PASS_PHASE_ORDER.md).

## Generated IR names no representation (layers 4 to 6)

Generated IR (ADR 0003 layer 4) is the same for every target and makes no representation decision. Where a summary decides
(layer 5), generated IR names a logical operation, and that summary's per-function rewrite (layer 6) resolves it, so an edit
reruns only the functions whose operations or recorded reads changed. `--verify-ir` checks both ends:
`IrVerifier.verifyTargetFree` on each generated function, and each rewrite's own check that nothing logical is left.

| decision | what generated IR names | resolved by | status |
| --- | --- | --- | --- |
| target storage and runtime natives (TODO step 1) | n-ary `__string_concat`, boxed number text, `runtime.DynamicObject`, `$frame-bytes`, untyped allocators, plain element access | `IrTargetLowering` | done |
| value-array shapes | plain element access and array natives; `$array:clear-slot`, `$array:remove-at` for what no native does for every storage | `IrValueArrayElementRewrite`, per element type | done; the generator still skips the empty `ReadOnlyArray` singleton for value elements |
| empty `ReadOnlyArray` singletons | `$array:empty` of the result's element, no storage or allocator | `IrTargetLowering` marks typed reference ones (`$array:empty-typed`); `IrArrayFactory` names the singleton after storage selection, from the element then | done: generated IR names no representation helper; lane elements (value objects, tags) are left, see below |
| inline enum storage | enum values and arrays as declared | `IrInlineEnumLowering`, per enum | done: a function reads the layout of each selected enum it names |
| optional fields | places in an optional value field (`$optional-place:`: presence, value, read and write whole, method call, copy) | `IrOptionalFieldPlaces` right before `IrOptionalFieldStorage`, per declared place type; the copy at `IrOptionalFieldStorage` | done: `IrTypeAwareWalk`, `IrOptionalScalarFlow`, and `IrStaticNullChecks` read logical places directly |

## Per pass

Edit cost is allocations in the edit build; share is of the 123.1M. Order is by that cost, which is also the order of ports below.
The "label" of a measured span can cover two passes where the code runs them back to back.

| pass | class | summary (what it is a function of) | the rewrite may read | edit cost | share |
|---|---|---|---|---|---|
| IrInliner | (c), memoized | per callee: what the caller read of it (`FORM`, `CANDIDATE`, `COMPONENT` facts) | callee forms, object table | 31.2M | 25.4% |
| IrScalarClosures | (b), per-function memo, helpers derived, done | candidate closure types (`CHOICE`, from each function's closure uses and exposed signatures, minus the natives' and excluded); per type, the text of its ABI | per function type its types name: its ABI (`CANDIDATE`); per object: the inline enum stored as it; a declaration is mapped on its own | 11.2M | 9.1% |
| IrEnumRuntimeSpecializations + IrInlineEnumLowering (+Eligibility, Escapes) | (b), per-function memo, helpers derived, done | concrete enum specializations; `allowed` enums = union of per-function escape facts, closed over the type graph (`IrInlineEnumEligibility.STEP`); per selected enum, the text of its layout (storage, lanes and the declarations its payloads reach) | per enum it names: selected, its layout; by name: value objects, interfaces, structure storage | 11.2M | 9.1% |
| IrScalarArguments | (c), per-function memo, clones derived; rewrite done, fixpoint whole | `candidates`: functions whose value arguments/results travel as scalars; greatest fixpoint over the call graph, a session step (`CHOICE`) kept from what it reads of each function | per function it names: whether a candidate and as what, with its signature (`CANDIDATE`); per method name, whether a candidate implements it (`METHOD_NAME`) and the call's target (`METHOD`); per object its types and the called candidates' signatures name, its layout with the value objects it holds (`LAYOUT`) | 9.2M | 7.5% |
| IrValueArrayProgramRewrite | (b), per-function memos, done | concrete value-array element types (objects, enums, interfaces, statics, natives, all bodies); per element, the print of its layout | place-method bodies (cloned), helper bodies inlined by `ScalarLowering` (by their versions) | 8.7M | 7.1% |
| IrScalarReplacement | (a) | none | none | 7.6M | 6.1% |
| IrNullableScalarFlow | (c), per-function memo, specializations and helpers derived; rewrite done, fixpoint whole by choice | `candidates` with what each one's specialization splits, pruned by each one's analysis until stable; a session step (`CHOICE`) kept from the functions that may be one | whether there is any candidate (`ANY`); per function it calls, whether a candidate, with its arity, shape and result type (`CANDIDATE`); per method call, its target (`RESOLVE`) | 5.7M | 4.7% |
| IrVerifier (verification, not a rewrite) | per-function memo, done | reads recorded through `IrVerifyTable`s | tables | 4.2M | 3.5% |
| IrValueConstructors | (b), bounded | small `.new` value constructors (<= 16 blocks, <= 64 instructions) | the bodies of those constructors (inlines them) | 3.7M | 3.0% |
| IrEnumDynamicDispatch | (b) | enum box descriptors; `needsEqual/Reflect/Compare` flags merged from per-function call names | bodies only for reachability pruning of the reflective equalities (`EnumEquality(true)`) | 3.5M | 2.8% |
| IrValueInterfaceBoxes | (b), per-function memo, helpers derived, done | value objects with interfaces and the implementation signatures; a box's methods read the text of its plan, a cast the values it tests | signatures | 3.5M | 2.8% |
| IrTypedDispatch (`rewriteValueCalls`: (a); `generate`: (b) generator) | mixed | helper set = f(`$typed-dispatch:` names) | signatures | 3.4M | 2.8% |
| IrCheckedDynamicCasts | (a), per-function memo, helpers derived, done | none (helpers keyed by type, reading the declaration they test); the reflection helpers' casts are derived per helper | names | 3.4M | 2.7% |
| IrValueDynamicDispatch | (b) | suffix set from value objects and `$value$equality:` names | names only | 3.4M | 2.7% |
| IrOptionalFieldStorage + IrNullableScalarFields | (b), per-function memo, helpers derived, done / (a) | `plans` from the object table only; a rewrite reads the plans along each class it accesses, an accessor its plan | value-method bodies (cloned per owner/field/path, derived by version and the value declarations) | 3.0M | 2.4% |
| IrValuePhiScalarization (twice) | (a) | none | none | 2.4M + 0.9M | 2.6% |
| runtime-surface detection and the rest of `assemble` | (b) | which runtime helpers any call needs (a union of per-function facts) | none | 2.2M | 1.8% |
| IrObjectReflection.generate | (b) generator, helpers derived, done | helper set = f(declared natives, reflectable objects); each helper reads the prints of its native and layouts | signatures | 1.9M | 1.5% |
| IrOptionalScalarFlow + IrOptionalValueFlow.addHelpers | (c) fixpoint + (a) generator, per-function memo, scalar forms and helpers derived; rewrite done, fixpoint whole by choice | `candidates` = greatest set such that each `eligible(fn)` holds given the others; a session step (`CHOICE`) kept from the functions that may be one | whether there is any candidate (`ANY`); per function it calls, whether a candidate, with its argument and result types (`CANDIDATE`); per class, value and method, its declaration (`OBJECT`, `VALUE`), slots (`LAYOUT`) and resolution (`METHOD`, `UNIQUE`); per callee it passes a place to, what that reads (`CALLEE`, `snapshotOnlyReceiver`) | 1.0M | 0.8% |
| IrStaticNullChecks | (b), per-function memo, done | functions reachable from `__init` (call graph of per-function summaries) | none | 0.4M | 0.3% |
| IrGenericOwnerErasure.generate (+ IrMethodReferences) | (b) generator, helpers derived, done | helper set = f(call names, objects); an operation reads the text of what it dispatches to, a type test its classes, a method reference the method it calls | callee signatures | 0.01M | 0.0% |

Counting the table's rows, about 7 passes are (a), 12 are (b) and 4 are (c) (`IrInliner`, `IrScalarArguments`, `IrNullableScalarFlow`, `IrOptionalScalarFlow`; the
last three are the candidate-pruning fixpoints). The inliner is already memoized and is left for last.

Note on `IrValueConstructors`: it is "global" only in that it inlines small constructor bodies. It is (b) if the summary is the set of
small constructors with their bodies as contributions and the rewrite reads the summary instead of other functions.

## Interface

The interface of B.1 stands; this section fixes the rules a port must follow.

```
Pass<C, S>
  contribution(fn, view)      -> C     // optional; per function, cached by function identity, plain data
  summarize(contributions, tables, view) -> S   // optional; small, comparable by value
  rewrite(fn, summary, view)  -> IrFunction     // same object when nothing changes
  helpers(summary, view)      -> Array<IrFunction>
```

1. **What `rewrite` may read.** Its own function, the target profile, the program tables through `view`, and the summary fields it names.
   Never another function's body: a body that is needed becomes a contribution (a small value) of that function.
2. **What is recorded.** Every `view` read records `(query, digest of the answer)`. A cached rewrite is reused while its function is
   the same object and every recorded answer is the same. A read of a summary field is per key (a closure type, a candidate name), so
   one new key does not rerun every function.
3. **Summary type per class.**
   - (a): none; the cache key is the function plus the profile key.
   - (b): a value type of the pass: a set of names or types, or a map from name to a small record (for example `ScalarClosureSummary
     {closureTypes: Set<IrType>, excluded: Set<String>}`). Comparison is structural. An unchanged summary reuses every rewrite.
   - (c): `candidates:Map<String, Bool>` plus the dependency edges recorded while deciding each candidate. An edit re-decides the
     changed functions and the functions whose recorded reads include them (the cone); if a decision flips, the readers of that function
     are re-decided. A flip is the true cost of the semantics, not an artifact. The removal loop reads candidacy only through the view,
     so the cone is complete.
4. **Tables.** A pass names the tables it changes (objects, interfaces, enums, statics, natives). The change is part of its summary,
   not a side effect on a shared array. The ones that push into input arrays in place today (`IrValueInterfaceBoxes`,
   `IrOptionalScalarFlow`, `IrTypedDispatch.generate`, `IrGenericOwnerErasure.generate`, `IrObjectReflection`) change with their port.
5. **Check mode.** `--check-reuse` recomputes every reused rewrite, contribution and helper and compares with
   `HlFunctionEquality`-style structural equality; it names the pass, the function and the first differing instruction.
6. **Unported passes** run as one opaque step with the whole program, so every commit is correct.

## Order of ports

Superseded for the engine (2026-11-19, [QUERY_ENGINE.md](QUERY_ENGINE.md) step 4): a pass only gets reuse once every
stage before it keeps unchanged functions as the same objects, so ports go in pipeline order from the front. The order
below by edit cost remains the measure of what each port is worth.

By edit cost, with what must come first:

0. **The 3.4M floor.** Profile one of the five passes in finding 2 and remove the shared cause. No interface needed; up to 17M (14%).
1. **The framework commit**: the interface, the view, the opaque step, check mode. No pass moves in it.
   Landed in part: `compiler.ir.pipeline.IrPipeline` runs every frontend pass as an opaque, named stage in one ordered list per phase
   (`assembly`, `target`), with the target differences as stage predicates and the pass meter and the early prune's
   check hooks as stage properties. The interface, the view and the reuse check mode of rule 5 are still to come; the Wasm builders'
   passes are outside the lists.
2. **IrScalarReplacement and IrValuePhiScalarization** (a): 7.6M + 3.3M. They are the cheapest to port (no summary) and they follow
   the other passes' changes, so porting them first is the proof of the cache key, the unchanged-returns-same-object rule and check mode.
3. **IrInlineEnumLowering + IrEnumRuntimeSpecializations** (b): 11.2M. Done for the lowering: the summary is the `allowed` set
   (union plus one closure over the type graph, from the per-function escape contributions) with each selected enum's layout, and
   each function's rewrite reads them per enum it names, so a warm edit that changes no enum relowers only the edited functions;
   the whole-stage cache in front of it is deleted.
4. **IrScalarClosures** (b): 11.2M. Done: the summary is the candidate closure types (`CHOICE`, kept from each function's closure
   uses, `USES`), and each function's rewrite reads the ABI of each function type its types name (`CANDIDATE`), so a warm edit that
   changes no closure type's ABI rewrites only the edited functions; the adapters are derived from the type their name digests. The
   declarations are mapped one by one, a declaration that names no candidate type kept as it is, so the whole-table cache in front
   of the mapping (`IrStageMemos.scalarClosuresTableCache`) is deleted.
5. **IrScalarArguments** (c): 9.2M. The first cone fixpoint; the hardest port. Done after 2 to 4 so its re-clone and re-SROA loop can
   call ported passes. Done for the rewrite: each function reads, per function it names (itself, what it calls or takes as a
   closure, the target of a method call), whether that one is a candidate and as what (`CANDIDATE`), and per method name whether a
   candidate implements it (`METHOD_NAME`), instead of the whole candidate set as one fact; so a change of the candidates rewrites
   again only the functions that name one that changed (`ScalarArgumentsWarmEditMain`), and the clones read the same. The value
   layouts are read per object the rewrite's types and its callees' signatures name (`LAYOUT`, `IrInlineValueLayout.layoutText`:
   the object's declaration and those of the value objects it holds, transitively), not as one fact of every value object
   (`declarationsFact`), so an edit of a value object rewrites again only the functions that name it or one that holds it. The
   fixpoint is decided whole (the `CHOICE` step, kept while what it reads of every function holds), not by the cone of the
   changed functions, for the reasons step 7 gives.
6. **IrValueArrayProgramRewrite** (b): 8.7M.
7. **IrNullableScalarFlow, IrOptionalScalarFlow** (c): 5.7M + 1.0M; they reuse the mechanism of step 5. Done for both rewrites. In
   the nullable scalar flow each function reads whether there is any candidate (`ANY`), and only then, per function it calls or
   method call it makes, its target (`RESOLVE`) and whether that one is a candidate with its arity, shape and result type
   (`CANDIDATE`); so an edit that changes one candidate rewrites again only its callers (`NullableScalarFlowWarmEditMain`), and
   the specializations read the same. The optional scalar flow is the same: a function with an optional value reads `ANY`, and
   only then, per function it calls, takes as a closure or resolves a method call to, whether that one is a candidate with its
   argument and result types (`CANDIDATE`), and it reads the slots of each value it names (`LAYOUT`), never every value object as
   one fact (`OptionalScalarFlowWarmEditMain`); the scalar forms read the same. In both, the fixpoint stays whole and exact,
   behind the `CHOICE` step, by choice rather than as work left: the step is kept while the functions that may be candidates
   (those with a nullable scalar, or an optional value, argument or result) are the same, so an edit of any other function decides
   nothing again, and when it does run it re-analyzes only those functions. A cone (rule 3 (c)) would re-decide fewer of them, but
   for a greatest fixpoint it has to record each decision's reads, re-decide the readers of a flip transitively and start a cycle
   whose candidates come back from the optimistic set again, which is a second, harder to check implementation of the same answer
   (`--check-reuse` compares the kept choice with choosing now). What scales with the program is the rewrite of every function,
   and the per-callee facts already bound that by the callers of what changed, however the choice is made. A cone is worth
   building only once a profile shows the choice's own run, not the rewrites, in an edit's cost.
8. **The dispatch and helper-generating passes** (b): `ValueConstructors`, `EnumDynamicDispatch`, `ValueInterfaceBoxes`,
   `TypedInterfaceDispatch`, `CheckedDynamicCasts`, `ValueDynamicDispatch`, `OptionalFieldStorage`, `IrObjectReflection`,
   `IrGenericOwnerErasure`, runtime-surface detection, `StaticNullChecks`: 2% to 3% each; their gain is that the helpers become derived from
   summaries. If the floor of step 0 is fixed, the remaining edit cost of these is small, and they can be ported by need (name
   families, M3) rather than by cost.
9. **IrInliner** last: done, its entries are stage memo entries keyed by source version, with the facts it read; `IrInlineCache.memo` and its identity checks are deleted. Its 31.2M is the
   largest single item, but it already memoizes, so the question is why 625 changed functions cost 31M; that should be profiled
   before the port (the span also holds the per-build setup: object table, fingerprints, cleanup of every function).

## Open questions

- Is the 3.4M floor one shared helper? (Step 0 answers it.)
- The inliner span: how much of its 31.2M is per-build setup that scales with the program, not with the edit?
- `IrStaticNullChecks` is a (b) pass over a call-graph summary: each function gives what it calls and where its closures and
  arguments flow (`IrInitCalls`, kept by version), and the `__init` reachability is solved from those each build.

## Enum escape reach and array factories

`IrEnumEscapeReach` owns the transitive storage reach used by
`IrInlineEnumEligibility`, `IrClosedEnumTagAbi` and reflected Dynamic descriptor
registration. It follows class and anonymous record fields, inherited interfaces and fields, registered reflection layouts,
static fields, containers, erased map contents and closure environments. The
callers supply their escape roots and whether a verified callable adapter covers
a value boundary; none maintains a second reference-reach traversal. Opaque
native handles are reference leaves at the native ABI; a reflective root reaching an erased map
through a field follows the indexed contents and captured receiver types.

`IrArrayFactory.NAME` is a typed logical allocation intrinsic. Its output carries
`Array(element)` directly; it has no Dynamic temporary or descriptor. After
storage selection, lane factories consume requests for their shapes and the
ordinary factory emits the physical allocator. Closed tags therefore request an
I32 allocation at emission, without matching an allocation/cast instruction
sequence. Ordinary checked reference allocations acquire their descriptors only
when that physical factory is emitted. The interpreter executes the typed
intrinsic directly; standalone backends use the same physical factory on an
immutable program view if no frontend lane pipeline has run.

`IrArrayFactory.EMPTY` (`$array:empty`) is the empty `ReadOnlyArray` the same
way: generated IR names only the element, the target lowering makes a typed
reference one `EMPTY_TYPED`, and the factory names each one's lazily made
singleton (`$array:empty:<allocator>:<element>`) from its element after storage
selection: the allocator of the element's kind (`IrArrayNatives.kindOf`), or a
typed one. No lane factory takes the request yet, so the generator skips value
elements, and an element that lane selection makes a tag (`EnumTag`) still gets
a typed reference singleton, which fails at run time.

The reach query memoizes value and reference shapes independently, indexes static
fields by owner and map writes/captured receivers by their semantic carrier, and
shares inherited-interface indexes across queries. A 32-level diamond value graph
checks that shared children are visited once rather than expanded per path.

**a1 debt:** runtime array natives still lack declared operation roles.
`IrArrayRuntimeNatives` is the single exact-name registry used by enum escape
classification and tag escape adaptation; unknown names are never exempted by
a prefix. Replace this registry with native roles when the runtime-surface
migration reaches arrays.
