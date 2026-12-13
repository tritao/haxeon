# Haxeon follow-ups

Concrete gaps found while compiling Materia and while matching stock Haxe.
Longer-term direction is in `ROADMAP.md`.

- **Spike: bundle a C compiler with Haxeon** (after the app template). Apps
  that use native packages build C and C++ with the user's toolchain
  (`docs/design/WEBSITE.md`, native code), which on Windows means Visual
  Studio Build Tools. Build NativeKit and an ahead-of-time app with a pinned
  `zig cc` on Linux and Windows: correctness, the size it adds, and whether
  its GNU ABI mixes with the MSVC-built VM and runtime. macOS keeps the Xcode
  tools (Apple's SDK is not redistributable) and Android the NDK either way.

- **No HTTP server.** NativeKit has the `nk_http` client and `nk_transport`
  listeners, but nothing serves HTTP. Beartooth needs one for the game
  server's asset endpoint and for its asset service (Beartooth
  `plans/NET.md` ND-D14, `plans/ASSETS.md` AS-D9):
  - HTTP/1.1 with keep-alive, request and header size limits, streamed
    request bodies (uploads are verified while they arrive) and file
    responses with `Range`;
  - Server-Sent Events, or a long-poll, for watching channel heads;
  - polled from the host event loop like `haxeon.rpc`, with bounded queues;
  - no TLS: a reverse proxy terminates it.

  The server itself belongs in NativeKit as `nk_http_server`: llhttp for
  parsing on a private libuv I/O loop, with file responses served on the I/O
  thread (NativeKit ADR 0020, proposed pending a spike). Haxeon binds it
  through HXI and polls its events. HashLink's `uv.hdll` then has to share
  NativeKit's libuv or be disabled, so the process links one copy.
- **No BLAKE3.** Beartooth addresses stored bytes by BLAKE3-256
  (`plans/ASSETS.md` AS-D3). Bind the official C implementation, with its
  SIMD paths, through HXI: one-shot and streaming hashing, checked against
  the official test vectors.
- **Simplify NativeKit shader reflection.** Upstream `bare_json`, declared
  uniform layout, and live shader replacement are tracked in
  [docs/design/APP_PLATFORM_CLEANUP.md](docs/design/APP_PLATFORM_CLEANUP.md)
  step 7. Writing shaders in Haxeon itself is deferred to
  [docs/design/SHADERS.md](docs/design/SHADERS.md).

## Compiler follow-ups

Open items from the architecture plan's typer and service steps
(`docs/reports/2026-11-architecture-review.md`, phases 2 and 3).
The repeated type test after `__exception_matches` and typed payloads for
regular recursive generic enums are in the next section.

- **Reachability: the rest of a liveness flip.** Each function's liveness after the dispatch walk and the prune's walk is a value
  of the session's database (`IrLiveness`), the prune and the dispatch walk's readers keep what they made while no function's
  liveness changed, and the steps after the prune that read every function hold when a function that gives them nothing (an inert
  summary, `IrWalkMemo.inertWhen`) is made live or dead
  ([docs/design/REACHABILITY_WALK.md](docs/design/REACHABILITY_WALK.md#steps-after-the-prune-a-flip-costs-only-the-steps-it-gives-something-to)).
  The frontend verifier's prepared program holds across such a flip too: it forgets the functions that left and prepares only
  those that joined (`IrVerifyFunctions`). Walks that look up functions by name (`scalar-closure-choice`, `enum-dispatch-dropped`)
  record the names they checked (`IrWalkMemo.presence`) so they also hold across unrelated inert flips. Left: `inliner-components`
  (whose result is position-indexed and whose caller's call edges change on any reachability flip anyway), and a method made live or
  dead, which changes its class's entry and so the tables every step reads. Nimony's
  DCE writes one live set per module (`doc/internals/ic.md` there). The redo of the early prune still needs each helper recorded
  with what it serves (`docs/design/WARM_REBUILD_REUSE.md`).
- **A persistent standard-library cache (low value for now).** Nimony builds
  its standard library once per compiler build and options key and shares it
  between builds. Haxeon loads only the standard-library modules a program
  reaches, so a small program's compile is already short: a program using
  `Map`, `StringBuf`, `haxe.Json`, `StringTools`, `Reflect` and `Date`
  compiles in about 0.1 s in the worker, against about 1 s for the whole
  `haxeon build`. Measure the standard library's share of a large program
  (the self-compile, the app) before planning it. The cacheable layer would be
  the typed or early IR of standard-library functions (passes, pruning and
  specializations depend on the program), once the typer runs on the query
  engine and memos own their outputs (ADR 0003 decisions 11 and 14).

- **Generic code is typed once (plan step 2.7) — done 2026-12-13.** Each generic body is
  typed once under its declaration's name and every function made from it is that typing
  copied, renamed and elaborated; the check units `checkGeneric`, `checkAbstractMember`'s
  generic case, `checkEnumMethods` and `TypingOutput.checkOnly` are gone
  ([GENERIC_TYPING_ONCE.md](docs/design/GENERIC_TYPING_ONCE.md), "typed once"). Typing the
  self-compile allocates 5% less. Left: measure typing on the UI showcase, where the check
  units were most of the repeated typing.
- **Error recovery (plan step 2.4) — done 2026-12-13.** The language service's
  approximate typer (`SemanticIndex.indexRecoveredSyntax`, completion's recovered
  locals and qualifier types, navigation's recovered type symbols) is gone. Editor
  analyses parse a module that does not parse with the recovering parser and type
  the repaired syntax with the real typer, and a body that fails is typed again for
  the editor alone, keeping the statements that typed, so completion, hover and
  definition inside the function being edited use typed information. The build
  still fails on both, and neither changes the typed program. Next in the service
  lane: the Android reload crash (below).
- **Share the compile-server session with `haxeon lint` — done 2026-12-13.**
  `haxeon lint` runs the read-only typed rules (`unbound-local`,
  `throw-non-exception`, `module-namespace`, `integer-text`) in the warm session
  `haxeon check` keeps for the project (`CompilerServerProtocol.Lint`,
  `TypedLint.findInSession`). Each body's lint facts are kept with its module and
  in the query store, so a warm or restored session reports what the one-shot lint
  does. `--no-server`, `--fix`, the other rules and files outside the program lint
  in a process of their own. Left: share the session with the LSP.

### Structure after the memory work

Design debt and levers left once the peak work lands:

- **Ownership by lifetime instead of one-shot switches.** Partly done: what
  only a next build reads is in `SessionScope` (stage memos, HashLink function
  queries, published objects, owner specializations, the pipeline snapshot and
  its stored form, the stored HLC/Wasm units, the inline cache, the pipeline
  inputs, type uses, registration, parallel-safety and retention caches). A
  build reaches it only as `CompilationContext.session`, null without a
  session, so a one-shot build never writes it and the release hooks for it
  are gone; `context.options.keepSession` is read once, where the context is
  made. The scope also holds the HashLink backend's kept function indices,
  the unit IR facts the prune and retention read, the stored purity nodes
  (`ProgramPurity.update` takes them, null without a session) and the
  reachability walks. Each module's part (declaration type digests,
  inferred signatures, body references) is a `ModuleSessionRecord` on the
  module, written only through `SessionScope.moduleRecord`, so it is copied
  and rolled back with the module and a one-shot module has none. What
  `releaseFrontendRecords` still drops on a one-shot build is build data
  every build makes as it goes (dependencies and their resolution reads, key
  path uses, structures, left-out bodies, canonicalization's records). The
  inliner memoizes and publishes its forms only when it has the session's
  stage memos (`IrInliner.run`), so no IR stage reads the switch.
- **Target-free IR, then representation decisions as summaries** (ADR 0003
  layers 4 to 6, M2). Our IR is already MIR-shaped; what it lacks is MIR's
  line between generic IR and layout decisions, so no new IR layer or type,
  only that line enforced inside the IR we have. In order:
  1. Done: `IrGenerator` reads no `TargetProfile`. Generated IR takes the
     portable form (n-ary `__string_concat`, `__std_string` of a boxed
     number, `runtime.DynamicObject` literals, `$frame-bytes`, untyped array
     allocators, plain element reads and writes, direct map values), with
     `IrBody.OWN_STORAGE` marking stores into fresh storage of Dynamic or
     nullable elements. The `target-lowering` stage (`IrTargetLowering`)
     rewrites it per profile, and `--verify-ir` rejects target helper names
     in generated IR (`IrVerifier.verifyTargetFree`). Wasm output is
     unchanged; HashLink's prints an Int or Float of any type (an Int-backed
     abstract too) unboxed. Left for step 2:
     - The stage costs the HashLink self-compile about 0.4% instructions:
       it edits 6,930 of 25,038 functions, which hold 86% of the IR rows
       (interpolations, typed allocations, Dynamic array reads), so most
       bodies are copied once more. When a summary pass moves to layer 6,
       measure merging this rewrite into the first rewrite that already
       copies those bodies.
     - Done: generated IR names no representation helper. An empty
       `ReadOnlyArray` is `$array:empty` of its element; the target lowering
       makes a typed reference one `$array:empty-typed`, and the array factory
       names its singleton after storage selection (`$array:empty:<allocator>:`),
       from the element then (`IrArrayNatives.kindOf`), so a nullary enum's
       empty array the enum lowering made `I32` is an `i32` one. `--verify-ir`
       rejects the singletons in generated IR and any request left.
     - Map `values()` of boxed values calls `__array_check_cast` explicitly,
       and stdlib's `JsonParser` calls `__reflect_dynamic_object`, so the
       verifier allows both names.
     - The headerless map lookup now splits blocks in the target stage, after
       generation; any pass that keyed on the old block order should key on
       the rewrite instead.
  2. Done: inline enum storage, scalar arguments and closures, value-array
     shapes and the three fixpoints are a summary on the query engine plus a
     local rewrite each, in edit-cost order
     ([IR_PASS_INVENTORY.md](docs/design/IR_PASS_INVENTORY.md)).
     - Done: value-array shapes. The generator names no value-array storage:
       an element of a value-object array made empty (`__array_clear_slot`)
       and a removal by value are the logical `$array:clear-slot` and
       `$array:remove-at` (`IrValueArrayElementRewrite`), which the
       value-array rewrite's per-element pass (on the engine, keyed by the
       element's layout print) makes `__value_array_clear` and
       `__value_array_remove_at`. `--verify-ir` rejects value-array helpers
       and natives in generated IR and any logical operation the rewrite
       leaves (`IrValueArrayLanes`). Output is byte-identical. Empty
       `ReadOnlyArray` singletons for value objects, `EnumTag`s, and
       inline-stored enums now flow through the same `$array:empty` request
       and bind to their lane allocator in `IrValueArrayProgramRewrite`.
     - Done: inline enum storage. The summary is the eligibility's decision
       (`IrInlineEnumEligibility.STEP`, from each function's uses) and, per
       selected enum, the text of its layout (its storage and lanes, and the
       declarations its payloads reach). Each function's rewrite
       (`IrInlineEnumLoweringPass`) reads whether each enum it names is
       selected and, when it lowers, the layout of each selected one, plus by
       name the value objects, interfaces and structure storage it reads; the
       helpers and escape adapters read their enum's layout. A warm edit that
       changes no enum's storage relowers only the edited functions, and one
       that changes an enum relowers only that enum's readers
       (`InlineEnumWarmEditMain`). The whole-stage cache
       (`IrStageMemos.inlineEnumLoweringCache`) and its program-wide layout
       print are gone. Output is byte-identical. The per-function stage
       (`IrFunctionStages.run`) already visits only the changed functions;
       what a body edit paid around it was the declaration setup (both
       layout planners, the selected shapes, the mapped enum, interface,
       static and object tables and their object table), made again every
       build. That setup is now a declaration-level memo
       (`IrInlineEnumSetup`, `IrStageMemos.inlineEnumSetup`), kept while
       the enum, object, interface and static tables, the target, its
       canonical objects and the eligibility's selection are the same, and
       made again and compared under `--check-reuse`. Left: the
       eligibility memo's check (which settles every function and the
       tables) and the escape adapters' derivation still run each build.
     - Done: scalar closures. The summary is the candidate closure types
       (`IrScalarClosures.CHOICE`, from each function's closure uses and
       exposed signatures) and, per type, the text of its ABI; each
       function's rewrite reads the ABI of each function type its types
       name, and the adapters are derived from the type their name digests.
       The declaration tables are mapped one declaration at a time, keeping
       one that names no candidate type as it is, so the whole-table cache
       (`IrStageMemos.scalarClosuresTableCache`) is gone. Output is
       byte-identical.
     - Done for the rewrite: scalar arguments. The candidates are still
       chosen whole (`IrScalarArguments.CHOICE`, the greatest fixpoint, kept
       while what it reads of each function holds), but a function's rewrite
       and a clone read only, per function they name, whether it is a
       candidate and as what with its signature (`CANDIDATE`), and per
       method name whether a candidate implements it (`METHOD_NAME`), not
       the whole set as one text: a change of one candidate rewrites again
       only the functions that name it (`ScalarArgumentsWarmEditMain`). The
       value layouts are read per object a rewrite's types name (`LAYOUT`,
       its declaration and the value objects it holds), not as one fact of
       every value object, so an edit of a value object no candidate call
       names rewrites no caller again. Output is byte-identical. The fixpoint
       stays whole, as the two below (see the last item).
     - Done for the rewrite: the nullable scalar flow. Its choice stays the
       whole, exact fixpoint (`IrNullableScalarFlow.CHOICE`, kept while the
       functions that may be candidates are the same); each rewrite and
       specialization reads whether there is any candidate (`ANY`) and then,
       per function it calls, whether that one is a candidate with its
       arity, shape and result type (`CANDIDATE`), so a change of one
       candidate rewrites again only its callers
       (`NullableScalarFlowWarmEditMain`). Output is byte-identical. A cone
       over the choice is not planned for it: the step reruns only when a
       function that may be a candidate changes and then re-analyzes only
       those, the rewrites are already bounded by the callers of what
       changed, and an incremental greatest fixpoint would be a second
       implementation of the same answer (IR_PASS_INVENTORY.md, step 7).
     - Done: optional fields. The generator names no optional field storage
       (`IrOptionalFieldPlaces`): a place in an optional value field is the
       declaring class, the field and the path in it, as the `FieldGet`s
       `$optional-place:present:` and `$optional-place:value:` (also a
       `FieldSet`) and the calls `$optional-place:get:`, `set:`, `call:`
       and `copy:`. A per-function stage right after the target lowering
       gives each the slot or helper `IrOptionalFieldStorage` names, as the
       passes up to the storage stage read those, reading per read whole the
       declared type at its place (`UNWRAPPED`); the copy stays for the
       storage stage, which makes it slot by slot. `--verify-ir` rejects
       optional field helpers, optional value boxes and undeclared inline
       slots in generated IR, and any place operation left at the end.
       Output is byte-identical. Left: the passes between the two stages
       (the optional scalar flow, the static null checks, reflection) still
       read the slots and helpers, so the resolution runs first rather than
       at the storage stage; a nullable scalar field's slots are declared
       (ADR 0023), and generated IR keeps naming them; `$optional-value:copy:`
       is a logical copy by value class, which the optional scalar flow
       resolves or makes a helper for.
     - Done for the rewrite: the optional scalar flow, the same way. Its
       choice stays the whole, exact fixpoint (`IrOptionalScalarFlow.CHOICE`,
       kept while the functions with an optional value argument or result
       are the same); each rewrite and scalar form reads whether there is any
       candidate (`ANY`), and only then, per function it calls, takes as a
       closure or resolves a method call to, whether that one is a candidate
       with its argument and result types (`CANDIDATE`), and the value slots
       per value (`LAYOUT`). So a change of one candidate rewrites again only
       its callers (`OptionalScalarFlowWarmEditMain`). Output is
       byte-identical.
     - Not planned: the fixpoints by cone, unless a profile shows the
       choice's own run, not the rewrites, in an edit's cost
       (IR_PASS_INVENTORY.md, step 7).
  3. Each summary's helpers get structured identities with it (the largest
     families: `$scalar-closure`, `$value-array`, `$lane-*`, `$hl`, `$wasm`),
     so a helper exists exactly while a summary needs it.
     - Done: `$scalar-closure`. Each helper `IrScalarClosures` makes declares
       `ScalarClosure(type, role)`: the logical closure type and its role
       (signature check, erase, restore, erased call, restored call; erase
       and restore also of a nullable closure type). `--verify-ir` checks
       each role's signature against the declaration (`AuditVerifierMain`
       rejects the malformed ones). The receiver-query natives keep one
       opaque name per closure type; HashLink lowering and the interpreter
       recognize them by their runtime symbol
       (`IrScalarClosures.RECEIVER_QUERY`), as the Wasm builders already
       did. Nothing parses a `$scalar-closure:` name. IR body codec 9,
       canonical IR 29, query store 35. Output is byte-identical. Left: the
       restored call keeps its `IrScalarArguments.PREFIX` name, which belongs
       to the scalar-arguments family; `$value-array`, `$lane-*`, `$hl`,
       `$wasm`.
     - Done: `$value-array`. Each element, factory, bridge and place helper
       the value-array rewrite makes declares its operation as a provider of
       its element (`ValueArrayGet` ... `ValueArrayIteratorNext`, their
       `ValueArrayOptional*` forms in the components wrapper,
       `ValueArrayPlaceRead`/`Write`, `ValueArrayMethod`,
       `ValueArrayAllocate`/`Retype`, `ValueArrayBridgeRead`/`Write`/
       `Accepts`), in place of `value-array-element:<name>` and
       `value-array-access:<name>`. The scalar lowering selects the helpers
       it expands, the scalar call ABI admits the boundaries, and the
       inline-enum check finds the bridge's descriptor test by these
       declarations; `--verify-ir` checks each operation's signature against
       its element (as declared, or as Wasm's Dynamic erasure rewrites it),
       and `AuditVerifierMain` rejects malformed ones. Names are linkage
       only; `verifyTargetFree` still rejects the namespace in generated IR,
       a namespace test that reads no meaning. IR body codec 10, canonical
       IR 30, query store 36. Output is byte-identical. Left: the Wasm GC
       builders' own `$value-array:runtime:`/`:scalar:` functions belong to
       the Wasm GC family; `$lane-*`, `$hl`, `$wasm`.
     - Done: `$lane-runtime`. Each portable lane policy helper
       `IrValueLaneRuntime` builds declares `ValueLaneRuntime(role)` (one of
       the 14 `IrValueLaneRole` values) in place of `GeneratedHelper`.
       `WasmValueLaneRuntime.attach` detects already-linked policy functions
       by `ValueLaneRuntime(_)` rather than prefix matching, `IrScalarAbiEligibility`
       excludes `ValueLaneRuntime(_)`, and `--verify-ir` checks each role's
       exact signature (`AuditVerifierMain` rejects malformed ones). IR body
       codec 11, canonical IR 31, query store 38. Output is byte-identical.
       Left: `$lane-storage:` primitives, `$hl`, `$wasm`.
     - Done: `$word`, `$lane`, `$lane-storage` and the `$hl` frame
       storage, with the receiver and reference checks. The calls no
       function implements are intrinsics (`IrIntrinsic`, classified once
       per symbol): the verifier, HashLink and HL/C lowering, Wasm lowering,
       the interpreter and the reports switch on it, and `--verify-ir`
       checks each one's signature. Each lane storage native is found by its
       runtime symbol (`IrLaneStorageOperation`) and the verifier checks its
       signature; the Wasm storage builders and the native C generator read
       it and each policy function's `ValueLaneRuntime(role)` instead of
       names (`AuditVerifierMain` rejects malformed ones). Persisted formats
       unchanged. Output is byte-identical. (`readsValueArray` in `IrLoopBounds`,
       `IrLicm`, `IrBoundsCheckElimination`, `IrGvn`, and `IrLoadStoreForwarding`
       check `IrScalarWordBits.isTransport(sym.intrinsic())`, `WasmScalarReturn`
       / `WasmScalarRethrow` are `IrIntrinsic`s verified by `--verify-ir`, and
       `$wasm:closure-receiver:` queries are recognized by `IrScalarClosures.RECEIVER_QUERY`.)
     - Done for the helpers: value Dynamic, value interface, typed dispatch,
       checked cast and generic erasure. Each helper already declared its
       operation as a provider of its subject; `--verify-ir` now checks each
       operation's signature against it (`CheckedCast`, `InterfaceUnbox`,
       `InterfaceCast`, `InterfaceTypeTest`, `InterfaceBox`,
       `TypedDispatchEntry`, the typed dispatcher's `DynamicDispatch`,
       `GenericErased`, `GenericTypeTest`; `AuditVerifierMain` rejects
       malformed ones). The value Dynamic equality finds each struct's
       equality by its declared `Equals` rather than the `$value$equality:`
       name, and the value-array rewrite recognizes a checked removal's cast
       or interface unbox by its declaration, and the Dynamic equality's
       arms go in type order. No wire format changes; the compiler's output
       is byte-identical, and of the fixtures only
       `struct-array-dynamic-equality` changes: the arms of its two
       colliding type ids swap. `IrObject.boxedValue` and `IrObject.inlineEnum`
       now carry structured object roles from `IrValueInterfaceBoxes` and
       `IrInlineEnumLayout` (canonical IR 36, query store 53, verified by
       `IrVerifier`), eliminating `$value-interface-box:` and `$inline-enum:`
       prefix checks across IR passes. `IrSymbol.request` (`IrCallRequest`)
       decodes `$typed-dispatch:`, `$generic-erased:`, `$generic-type-test:`,
       `$enum-dynamic-box:`/`view:`, `$optional-value:`, and `$optional-place:`
       requests once on symbol interning instead of re-parsing strings/JSON/Base64
       in every pass. Left: the typed dispatch tables and the inliner still read
       entry names of scalar-ABI copies, which do not carry the original's declaration.
     - Done for the helpers: enum Dynamic test and equality/reflection and
       inline enum case helpers. Each declares what it is by kind:
       `EnumDynamicBox(type, view)` (the type-aware walk's `BoxDynamic`/
       `ViewDynamic` of its enum), `EnumDynamicTest(type, exact)`,
       `EnumDynamicEquality(reflective)` and `InlineEnumCase(type, role)`
       (construction, payload read, null value, case index, null test),
       in place of `GeneratedHelper` and a provider detailed by the helper's
       name. The verifier's and the inline-enum eligibility's descriptor
       checks read these kinds, not the `$enum-dynamic-test:` prefix or the
       dispatchers' names; `--verify-ir` checks each kind's signature (and
       the unbox's) against its enum, as declared or as Wasm's Dynamic
       erasure, the closed enum tag ABI or the inline storage rewrites it
       (`AuditVerifierMain` rejects malformed ones). IR body codec 12,
       canonical IR 33, query store 47. Output is byte-identical. `IrEnum.declaration`
       now carries the base enum declaration from `TypedEnum.specializationOrigin`
       (canonical IR 35, query store 52), removing `EnumRuntimeType.declaration`
       name splitting from `IrEnumRuntimeSpecializations`, `IrEnumDynamicDispatch`,
       and `IrInlineEnumEligibility` (verified by `IrVerifier`). `IrObject.inlineEnum`
       identifies inline enum value records and `IrSymbol.request` decodes
       `$enum-dynamic-box:`/`view:` once on symbol interning. It also decodes the
       tag adapters (`TagAdapter(enum, box)`), the inline enum boundary
       providers (`InlineEnumBoundary(enum, box)`) and the Dynamic enum equality
       dispatchers (`EnumDynamicDispatcher(reflective)`, which typed code's
       `Type.enumEq` on Dynamic values calls), so the tag lowering's boundary
       scan and escape rewrite and the enum dispatch summary switch on the
       request, not on the names. Persisted formats unchanged; output
       byte-identical.
     - Done for the helpers: optional field, optional value and nullable
       scalar helpers, and the nullable scalar flow's call boundary. An
       optional field's helpers declare `OptionalField(owner, field, path,
       role)` and a nullable scalar's `NullableScalar(scalar, role)`, in
       place of providers detailed by the helper's name; a specialization of
       a scalar-ABI function declares `NullableScalarArguments(true)`, not
       `GeneratedHelper`. The nullable scalar flow builds its helpers from
       the requested role (kept in its choice) and tells its own functions
       apart by kind, the optional scalar flow its clones; `--verify-ir`
       checks each declaration's signature (the optional value's copy, box
       and unbox too), an optional field's against the owner's physical
       slots (`AuditVerifierMain` rejects malformed ones). IR body codec 13,
       canonical IR 34, query store 48. Output is byte-identical. `IrSymbol.request`
       decodes `$optional-value:` and `$optional-place:` operations/copies once on
       symbol interning, and `$optional-field:method:` as
       `OptionalFieldMethod(owner, field, method, path)`, which the optional
       field storage and the type-aware walk switch on instead of parsing JSON
       per call. `IrSymbol` precomputes `FLAG_SYNTHETIC`, `FLAG_BOOT_INIT`,
       `FLAG_OPTIONAL_FIELD`, and `FLAG_TARGET_LOWERING` once on interning (replacing
       hot string-prefix checks across `IrVerifier`, `IrNonNullFields`, `IrTypeAwareWalk`,
       `IrProviders`, and `IrOptionalScalarFlow`), while `$l<num>:<name>` local-prefix
       decoding is unified in `DebugNames.stripLocalPrefix`. `IrObject.optionalComponents`
       and `IrObject.nullableResult` declare the optional scalar flow's components
       wrappers and the nullable scalar flow's result pairs (canonical IR 37, query
       store 56), so scalar replacement and the reflectable objects read the role,
       not the name; `--verify-ir` checks each (one role per object, a wrapper is a
       value other than its value class, a pair is exactly its flag and payload;
       `AuditVerifierMain` rejects malformed ones). Object rewrites that only
       change fields copy the rest (`IrObjectTools.withFields`), so a role added
       later is carried over. Output is byte-identical.
  4. Done: the Wasm module builders' interleaved passes moved into the target
     layer. `WasmLinearTargetIr` and `WasmGcTargetIr` run closure escapes and
     adapters, interface boxes and checked casts on the adapters, the scalar
     ABI, field flattening, scalar replacement, release enum runtime types and
     the lane runtime, with the reachability those keep alive, and hand their
     decisions to the module builders, which emit that IR without rewriting
     it. Output is byte-identical. Wasm GC scalar-replaces only the bodies it
     emits (`WasmGcTargetIr.bodies`); its type plan and tables read the
     flattened program, as before.
- **Finish integer identities** (ADR 0003 M3,
  [INTEGER_IDENTITIES.md](docs/design/INTEGER_IDENTITIES.md)): hot IR passes,
  `IrSymbol` unification (`SymbolTable`), `IrBuilder` symbol caching, binding
  ids (declaration numbers, `TypedLocal`), walk/prune results (`SymbolMap<Bool>`),
  `IrObjectTable.ofIndex` across all 9 `IrProgramIndex`-backed IR passes, and
  `DeclarationFacts.memberIdsBySymbol` / `readMemberBySymbol` (`MemberAccess.memberBySymbol`)
  are done. Left: class tables until `IrType` carries ids, and remaining string-keyed
  typer callers on `DeclarationId`.
- **Cached compilation units** (ADR 0005): class-body typing, memoized IR
  passes, HL lowering/relocation, and `DigestStore` are parallelized; persistent
  compilation-unit caching remains.
- **Language-service latency.** The perf guard benchmarks compile-server
  edits (`scripts/perf-guard.py`, incremental part); language-service
  rebuilds (latency, memory) are not benchmarked.
- **Null safety: maximum by default across Haxeon.** (Core rollout complete.)
  1. `"strict-threaded"` in `haxeon.toml`, `?.` safe navigation, `@:escaping`
     closure checking, constructorless-class `warn` reporting, constructorless
     `struct` init handling, per-package `CompilerInputs.ownPaths` scoping,
     strict null safety on all `packages/*` and `stdlib/std/*` (205 host /
     160 wasm32 modules clean; `haxeon doc --standard-library` checks `std`
     strictly, so `test-package-modules.sh` guards all 205 on host in-tree;
     left: a wasm32 guard, which needs the doc build to skip host-only
     modules), `compiler.ir` `@:nullSafety(Strict)` (except
     `IrBodyColumns`), module-level function checking, and flipping
     `PackageManifest`'s default `nullSafety` from `Off` to `Strict` (keeping
     `off` / `warn` as explicit opt-outs and legacy Haxelib/program manifests
     `Off`) are all landed.
  2. `IrNonNullFields` and `IrNonNullFacts` prove non-null instance fields,
     static fields (`GlobalGet`/`GlobalSet`), direct-call arguments, concrete
     method arguments (handling virtual overrides, dynamic receivers, and
     by-name reflection), direct-call returns (feeding back into fields and
     arguments), guaranteed-non-null `haxeon_runtime` natives
     (`IrSymbol.FLAG_NON_NULL_RETURN`), `CallClosure` receivers, `$reference:same`
     / `__string_equal` / negated null tests, multi-block constructor
     must-analysis (`constructorInitOf`), non-escaping self-field reads, and
     non-`Catch` flow inside `try`-bearing functions (cutting self-compile HL
     `NullCheck`s from 71,711 to 50,704, -29.3%; `HAXEON_IR_NONNULL_STATS=1`
     reports 5,521/11,169 ref fields, 1,550/1,633 ref globals, 5,928 returns,
     4,324 args).
  3. **Sound non-null IR (ADR 0041, long-term clean direction).** Carry
     non-nullability from the frontend into IR declarations/types instead of
     erasing `T` vs `Null<T>` and rediscovering it via whole-program heuristics.
     Enforce soundness once at untrusted boundaries:
     - Done: Stage 2 boundaries (`Array.resize` / `new Array(length)` per ADR 0030,
       out-of-bounds index writes per ADR 0031, `Type.createEmptyInstance` on
       strict classes, `IrObjectField.nonNull` + `Reflect.setField`/`deleteField`
       guards, `Dynamic`/`SafeCast` -> non-nullable reference checks, and
       legacy-to-strict call/field-write boundary checks), Stage 3 (`IrObjectField.nonNull`,
       `IrStaticField.nonNull`, and `IrBody.nonNullMask` for strict returns/args
       in `IrNonNullFields`, `IrVerifier` declaration assertions, and
       `$optional-reflect-native:` wrapper handling so heuristic `fieldInits`
       stacks with declared non-nullability: `fields=7,549/13,260`,
       `globals=1,637/1,691`, `returns=6,514`, `args=6,137`, `-207.2 KB` on the
       self-hosted `.hl`).
     - Left: Stage 4 (post-ADR 0006) toggle retirement below. Keep
       `IrNonNullFacts` for `Null<T>` flow narrowing.
  4. **Retire the `nullSafety` toggle (Dart 3 / Kotlin / Swift model).** Once
     all Haxeon code is converted (post-ADR 0006), make sound non-nullability
     unconditional in the Haxeon type system: remove `@:nullSafety(...)`
     annotations, the `"nullSafety"` manifest setting, and `Loose` mode,
     keeping only a single legacy-compat mode for Haxelib packages with
     boundary null checks.
- **Directory layout reorganization (done).** Flattened `compiler.ir.{model,text,names,verify,cfg}`
  into `compiler.ir`, flattened `compiler.ir.passes.{loops,target,inlining}` into `compiler.ir.passes`
  (eliminating every file-less root directory in `src/`), and renamed `compiler.tools` →
  `compiler.driver` and `src/tools` → `src/cli`. `IrGenerator.hx` and `BodyTyper.hx` remain
  the main decomposition candidates.
- **Does a plain `Compiler` build live by default?** The Compiler API with
  default options builds live (field migrations and all); decide whether that
  is the intended default.
- **The one-shot collection policy (measured 2026-12-13 — keeping `Throughput`).**
  `ProcessMemory.oneShotCompile` uses `CollectorMode.Throughput` (384 MB floor,
  `live_ratio=0`). Measured on the 905-file self-compile: `Throughput` averages
  15.5s wall / 38.3s user / 1,004 MB peak RSS; tying one-shot triggers to live
  data (`min=64 MB, ratio=0.50` -> 17.4s / 788 MB; `min=256 MB, ratio=0.75` ->
  17.5s / 899 MB; `low-memory` -> 18.3s / 790 MB) saves 10–21% RSS at a 12–19%
  wall-time cost from mid-phase re-marking. Keep `Throughput` as the default;
  `HAXEON_GC_PROFILE=low-memory` covers RAM-constrained environments.

### Generated code optimizations

Semantic and whole-program optimizations go in the IR (every backend gains, the
IR has Haxe's types, nullability, purity and the class hierarchy, and the cost
is paid at compile time, not at every start); machine-level ones in the fork's
JIT. Heavier passes run in release builds only, written on IR bodies.

- **First: measure.** A generated-code benchmark set in CI, and
  `IrOpportunityCensus` over real programs (the compiler, the apps), to rank
  the passes below by counts rather than by guess.
- **IR, landed:** devirtualization through the class hierarchy and closed-world
  monomorphic interfaces (`IrDevirtualization`, with warm-rebuild dependency
  facts), GVN (`IrGvn`) + LICM (`IrLicm`) + bounds-check elimination
  (`IrBoundsCheckElimination`), interprocedural escape summaries + read-slot
  cloning (`IrArgEscapeSummary`, `IrFreshArgumentClones`, `IrEscapeSroa`), and
  sparse conditional constant propagation (`IrSccp`).
- **JIT and VM:** keeping values in machine registers across operations; fused
  or unchecked opcodes that let IR proofs pay (bounds checks on plain
  `Int`/`Float` arrays, fused on ARM64); a profile-guided tier only much later.

### Known differences from Haxe still open

The Haxe code Haxeon rejects or runs differently is listed in
[LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md#not-yet-supported).

- **Enum constructors resolved through a generic's expected type (documented & pinned).**
  Documented in [LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md) as a deliberate
  Haxeon improvement and pinned by `tests/programs/enum-expected-generic.hx`.
- **Import order still decides a bare value name.** With no expected type,
  `var x = Set;` is whichever import comes last gives (`Op.Set` or
  `Ins.Set`), in Haxeon as in Haxe, so sorting imports can change behaviour.
  Types already have an order-independent rule (the most specific import
  wins, a tie is `E1029`); extend it to imported enum constructors and enum
  abstract values: two imports at the same rank giving one bare name, with
  no expected type to choose, is `E1029` at the use. Rejects code stock Haxe
  accepts, so it needs a decision; check the frozen perf inputs against it.
- **`haxe.io.Bytes.ofData` and `fastGet`.** Both take Haxe's `BytesData`,
  which Haxeon has no type for (`getData` returns the raw `hl.Bytes`). On
  HashLink it is an object holding the pointer and the length; here it would
  also have to keep the Bytes that owns the memory alive. Needs a decision on
  the type and on `getData`'s result.
- **Type names Haxe keeps and Haxeon's types drop.** A missing-member error
  spells a function type without its argument names (`Int -> Int`; Haxe:
  `(a : Int) -> Int` when the type has them) and a typedef'd structure by its
  fields instead of its name (`Point`): `TFunction` carries no argument names
  and a typedef resolves to its structure. Needs a decision on carrying
  display names in `CompilerType`.
- **Maps.** Enum keys iterate in insertion order where Haxe on HashLink
  prints them in declaration order.
- **Generic owners specialized from annotated and body-inferred members (done).**
  `TypeRepresentation.ownerNestsInStructure` checks both annotated signatures
  (`3c1041b09`) and unannotated field initializers / method bodies constructing
  structures holding the owner's type parameter (`generic-structure-member.hx`).
- **A failed bounds check reports the wrong line on HashLink (VM limitation):** an uncaught
  out-of-range read is reported at the function's `return`, where the C
  backend reports the access. Root cause is in the HashLink submodule
  (`vendor/hashlink/src/jit_x86_64.c:1119`, `OJitArrayGet`): every array bounds
  check in a function jumps to a single shared cold out-of-bounds stub emitted
  past the last bytecode op's PC, so `hl_module_resolve_pos` maps the stub PC
  to the function's final op. Fixing it requires per-op OOB stubs or a PC-to-line
  override in `vendor/hashlink`.
- **Anonymous structure field order** differs between a stock-built and a
  Haxeon-built program (watch-event JSON: alphabetical against declaration
  order). Haxe leaves it unspecified; decide what Haxeon guarantees and match
  stock HashLink where users see it (`haxe.Json`).
- **A class, interface or `Dynamic` value where a structure is expected.**
  `var o:{} = new Thing();`, `var p:{x:Int} = thing;` and
  `var m:{function f():Int;} = thing;` are `E1002`; Haxe accepts all three,
  and a write through `p` reaches the object. A structure is lowered as a
  class of its own, so a rule in `TypeRelations.isAssignable` alone would read
  another class's field slots (on Wasm GC the cast traps), and copying into a
  record (tried in `c618c16d8`, reverted) breaks identity and loses writes.
  It is slice 4 of [STRUCTURE_VALUES.md](docs/design/STRUCTURE_VALUES.md),
  now unblocked (slices 2a `IrType.Structure` and 2b `StructGet`/`StructSet`
  guards are landed). Haxe's rules there, checked with `--interp`: a method fits
  `{function f():Int;}` but not `{f:()->Int}`; `final y` fits
  `{final y:Int;}` but not `{y:Int}`; a `(get,never)` property fits only a
  structure field with the same access; a var fits `{var x(default,null):Int;}`;
  private and missing fields, enums and abstracts are rejected; `Dynamic` to a
  structure is an alias, not a copy.
- **A function returning a value where `Int->Void` is expected.** Haxe
  accepts it and drops the result; Haxeon rejects it. Decide whether that
  stays with `Void` as the unit type ([ERROR_MODEL.md](docs/design/ERROR_MODEL.md))
  or follows Haxe.
- **`new` through a typedef, edge cases (done).** `ConstructionCalls` now
  rejects omitting type arguments on a generic typedef whose target wraps its
  parameters (such as `typedef Q<T> = Box<Array<T>>` with `new Q(5)`), and
  reports `E1004` (`Cannot construct interface` / `Type "..." cannot be
  constructed`) instead of `E1007` "Unknown class" for interface and structure
  typedefs.
- **Lone surrogates (done).** `HL_NAME(__sys_print)` in `native/runtime/system.c`
  now writes UTF-8 directly on POSIX (replacing 3-byte WTF-8 lone surrogates
  `0xED 0xA0..0xBF 0x80..0xBF` with U+FFFD `"\xEF\xBF\xBD"` instead of round-tripping
  through `hl_sys_print`'s UTF-16->UTF-8 converter, which swallowed the following `\n`)
  and sanitizes lone UTF-16 surrogates to `0xFFFD` on `_WIN32`.

## Generated code, HashLink and Wasm (haxeon-e4's lane)

Planned in this order unless noted. Timings so far were taken on a loaded
machine; re-measure on a quiet one before acting on a ratio.

- **Drop the shared host heap once the web uses wasm-gc.** On the web,
  NativeKit's Emscripten host and Haxeon's `wasm32` guest share one linear
  memory, so the host's `malloc` is replaced by dlmalloc confined to a fixed
  arena below the guest heap (`vendor/nativekit/docs/wasm-host-memory.md`,
  `NativeKit::wasm_host_allocator`, `NK_WASM_HOST_HEAP_LIMIT`). With
  `wasm-gc` the guest's objects live in the engine's heap, so the host can
  have linear memory to itself with Emscripten's own allocator, and the arena,
  its limit and the adapter can go. Before that, check what still needs a
  byte region both sides address (buffers passed by pointer, audio worklet
  memory) and give those explicit shared buffers.
- **Wasm32 output determinism (fixed).** Audited all map iterations in
  `src/compiler/backend/wasm/`; fixed the unsorted iteration over
  `context.representation.model.scalarReferenceLocals()` in
  `WasmFunctionLower.hx`, which assigned synthetic GC root IDs (`-1, -2, ...`)
  in arbitrary map order and perturbed root-frame slot numbering/LEB128 lengths
  for functions with multiple scalarized value objects holding reference fields.
- **HashLink string maps stop a key at NUL.** `hl_hash_gen` and the key
  comparison in `vendor/hashlink/src/std/obj.c` read a NUL-terminated string,
  so `"a\0x"` and `"a\0y"` are one key in stock Haxe's `StringMap`. Haxeon
  rejects NUL in a String, so only code built by stock Haxe (the compiler,
  tools) can hit it: never put NUL in a map key there.

- **Erased generic owners with a specialized receiver (improved).**
  `IrGenericOwnerErasure` now inlines 2-arm erased field accessors (`own` + 1
  specialization) directly without a dispatch call and skips the already-tested
  `own` arm in `dispatchOf`. Plain class reads (`0.79 ns` vs stock `1.17 ns`)
  and structure reads (`0.79 ns` vs stock `6.61 ns`) are now faster than stock
  thanks to `IrSccp` + `IrLicm`; dynamic by-name reads remain the remaining gap
  in `benchmarks/structure-access`.
- **lru parity with stock (done).** `benchmarks/cross-lang/lru/1.hx` is now at
  parity with stock Haxe (`1000 1000000`: min 151.1 ms vs stock 153.9 ms;
  `10000 2000000`: min 289.6 ms vs stock 286.4 ms, within ~1%). `IrGvn` now also
  eliminates dominated redundant non-value `SafeCast`/`ExactCast` and reference-type
  `ToDyn` operations and treats `SafeCast` as non-mutating for field/array barriers,
  cutting `LinkedList.__remove` from 10 to 5 `SafeCast`s (41 -> 36 insns) and
  removing duplicate `SafeCast`s in `LRU.put`.
- **Regular recursion in generic enums stays typed (done).** `EnumRecursion.isNonRegularRecursive`
  classifies regular (`Tree<T> -> Tree<T>`, `A<T> -> B<T> -> A<T>`) vs. non-regular
  (`E<T> -> E<Array<T>>`) recursion in `BoxedDescriptor` mode; `EnumRuntimeRepresentations.storage`
  now erases only non-regular recursive generic enums to `Dynamic` and keeps regular recursive
  payload slots strongly typed (`EnumPayloadMetadataMain`).
- **Operations on `inline final` constants fold (done).** `IrSccp` folds
  `COUNT - 1` and the other Int/Float/Bool operations in bodies, and `IrLicm`
  hoists the captured array out of the read loop, so plain class reads are
  faster than stock (`0.81 ns` vs `1.17 ns`). An initializer folds through
  `InlineConstantEvaluator`, which now also converts an Int or Bool constant
  to text (`"n=" + COUNT`, rejected before; a constant String in bodies too),
  masks shift counts itself and folds `% -1` to 0 without asking the host.
  Float constants still print at runtime: each target formats digits its way.
- **Reads by name through `Dynamic` and erased generic owners are slower than
  stock** (`78 ns` vs `28 ns` and `14 ns` vs `7 ns` in
  `benchmarks/structure-access`). The by-name read is every dispatcher's last
  arm.
- **`IrClassTypeTests.CLASS_ID` / `__object_class_id` stays a call**, separate
  from the unguarded `IrOpcode.ClassId`: it takes any `Dyn` value and returns
  `-1` for null, primitives and closures.
- **Wasm exact object tests and `IrExactTypeFacts` (done).** Both Wasm32
  (`exactTypeTest` type-id load + compare) and Wasm GC (`ref.test` / root
  `struct.get 0` compare) lower exact object tests inline, and `WasmFunctionLower`
  uses `IrExactTypeFacts` + `PROVEN_CAST` to lower proven `SafeCast`s via
  `exactCast` without runtime checks.
- **Register allocation exact live intervals (done).** `HlRegisterAllocation`
  now computes exact half-open sub-instruction live intervals (`2 * i` for reads,
  `2 * i + 1` for writes) via a backward per-block walk and allocates slots with
  hole-aware linear scan (O(1) fast path + exact interval-disjointness check for
  lifetime holes, keeping exception-handler `thrown` registers live across
  protected blocks). On the 908-file `--build-mode=release` self-compile, `.hl`
  size dropped by 98.7 KB (`9,888,792` -> `9,790,131` bytes, 3-stage
  byte-identical).
- **Candidate HL fork opcodes (measure first):** fused `OIsExactType` (replaces
  4-op `OJNull` + `OGetType` + `OType` + `OJEq` on every exact-type guard), and
  fused bounds-checked array/span reads (`OGetArrayChecked` / `OSpanGet`).
- **Code size, smaller items:** shorter anonymous-structure names and a
  size-aware inlining budget.
- **Hand-built test programs runtime native registration (done).**
  `IrProgramAssembler.ensureRuntimeNatives(program)` (backed by
  `IrRuntimeSurface.ensureRuntimeNatives`) registers all standard runtime
  natives called by `program.functions`, used by `IteratorTypeDescriptorMain`.
- **The IR census is a `CompileOptions` field (`--ir-census`, done).**
  `CompileOptions.irCensus` (`--ir-census`, with `HAXEON_IR_CENSUS=1` kept as
  a fallback in `CompileOptions.fromArguments`) drives `IrOpportunityCensus`,
  `HlOpportunityCensus`, `WasmOpportunityCensus`, and `HashLinkBackendSession`.
- **The HashLink fork carries fixes upstream lacks:** a block that jumps to
  its own start is a loop (`696b2c1`), catch slots (`56f9452`), referenced
  registers in one stack home (`e289d5c`; upstream loses a callee's write
  through a reference in a try) and trap-region validation (`621c7ed`).
  Offer them upstream as patches, so merges stay easy. Waiting on the user's
  go-ahead, since it is outward-facing.

Held until other lanes finish: architecture plan §13 steps 4 (needs the
typer's drain order) and 5 (live pruning).

### Compiler speed

- **Optional scalar arguments through `$dispatch` (parked).** Calling a statically
  known target's flag-plus-value specialization removes most Bool box requests
  (1,265K to 329K on the self-compile) but saves no allocation, since small Ints
  and Bools already use the VM's shared boxes, and it cost +1.4% instructions:
  each specialization copies the whole method body while the boxed original stays
  for the vtable. The census put these boxes at about 0.33% of JIT time. If taken
  up again: make the boxed original a small adapter over the split body instead of
  cloning large bodies, and find the downstream cost with a symbolized profile first.

- **Live-mode server memory.** On the app template, the live server settles
  about 5% above `tests/perf/live-baseline.json` and still grows per edit. A
  heap diff between builds 4 and 12 shows about 67 IR functions with their
  bodies kept per build (held from the stage memos or the inline cache:
  `IrStageEntry.output`, `InlineMemo`, `IrLineageCell.fn`) and two large
  pointer-free blocks of unknown owner; the three retractable publications copy
  the type registry, object and inline caches and the assembler state instead
  of sharing them. The baseline predates recorded reads (`540848a15`): measure
  it before and after that commit before raising it. Sharing the publications'
  unchanged tables copy-on-write (forked maps and symbol pools, reused writer
  segments) was tried and set aside: it cut the self-compile server's live data
  by only about 4 MB and cost body edits about 7% of their instructions, since
  every lookup went through the fork. Paused behind signature-edit latency; if
  taken up again, share at publication granularity with no cost on the build's
  own lookups.
- **Edit-replay server memory, what is left.** The rise per edit was the
  process-wide table of source files, not the session or `IrSymbol`: spans name
  a file by a process-wide id (`SourceSpan`), so the table kept the text and
  bytes of every version of every edited file, and a session that started over
  kept the whole previous program's. A taken build now releases the text of the
  module sources no state it can return to holds, and a reset its compiler's
  (`Compiler.retireSources`); the slot, path, lines and declarations stay for
  the spans that still name them. On an 8-edit replay of the self-compile
  (census after each build, one IR thread) live data after edits 1 to 8 went
  from 1255 to 1333 MB to flat (1248 to 1244 MB); with `--check-reuse` resident
  memory after edit 7 went from 3.8 to 2.6 GB. Left over:
  - Resident memory is mostly pages the collector keeps mapped: about 2.4 GB
    for 1.25 GB live, and with `--check-reuse`, whose builds peak at 4.4 GB,
    2.5 to 3.0 GB. Measure resident memory against the census, not alone.
  - A retired version keeps its line table and declarations, about 8 KB a
    file: a session that starts over leaves about 7 MB for the self-compile.
  - Adding or removing a source file starts the session over (the request's
    `paths` are part of its identity), a cold build of the whole program.
  - A failed build leaves what it wrote to the stage memos (36 MB on the
    self-compile) until the next build rolls the database back.
- **Signature edits.** perf-guard's signature edit retypes about 1,350
  functions, the callers of the edited constructor, which all change; the
  inliner now redoes only those (958 functions). Most of what is left is per
  changed function: typing, IR generation, the assembly stages, lowering. The
  collections are a small part (about 4% of its instructions). The edit adds
  a function (the constructor's nullable-scalar adapter), so the dense
  function, string and type indices after it move and about 2,800 functions
  are relinked and encoded again, against fresh tables (see "A new constant,
  global or function relinks the functions after it" in WARM_REBUILD_REUSE.md,
  which says why this stays). Per function, load/store forwarding's field
  dataflow is the inliner's largest part.
- **What a kept build still does per function:** `HlLoweringView.holds`
  checks every kept function's facts (about 1% of a body edit), and the
  metadata tables are interned afresh and compared with the kept ones
  (`HlLinkRecord.fits`). A change to a String constant's literal also asks
  every String constant again.
- **The body edit outside IR assembly:** IR generation, the ABI description,
  generated helpers and the encode. Purity inference is per function already:
  each node keeps the facts its walk read, so a body edit walks the edited
  function alone and settles the fixpoint only where its dependencies moved
  (`PurityWarmEditMain` counts it). Its store now takes only the modules
  whose nodes changed, not every module's nodes rebuilt and sorted each build
  (body edit -3.5% of its instructions, generated body edit per unit -6%).
- **The small project's VM build and check allocate about 4% more** than
  their baseline (`vm_build_allocated_bytes`, `vm_check_allocated_bytes`);
  their instructions are at it. Not yet investigated.

Historical reference — the 2026-11-18 single-thread self-compile profile
(29 s; now ~9.0 s on multi-core after parallel typing/IR/HL lowering and
`SymbolId`/`IrSymbol` work) was flat: compiler code 48%, string-keyed maps
18.5%, allocation and GC 17.6%, string operations 7%, int-keyed maps 5%,
dynamic casts 3.6%. No caller of hashing or allocation was above 0.5%, so the
allocation work planned in `BindingWalker` and `CallResolver` was dropped
(about 0.3%). By phase: IR passes 39% (inliner 12%), typing 17%, HashLink
lowering 17%, IR generation and SSA 11%, parsing 5.5%.

- **Maps in Haxe instead of the HashLink fork's `maps.c`.** No new C map
  variants. Stage A is done: `std.collections.HashMap` is `@:generic` (keys
  and values in arrays of their own types, unboxed), mixes its bucket hash
  and keeps the hash in the bucket. `haxe.ds.StringMap` and `IntMap` are
  thin classes over it, with `haxe.Constraints.IMap` (no `copy()`: no
  covariant returns in implementations yet). `ObjectMap` implements `IMap`.
  Stage B step 1 is done: a String's `Hashing.hash` is the runtime's
  `__string_hash`, the hash `maps.c` keeps in the String (HL reads the field
  in place and calls the runtime only while it is 0; Wasm hashes the UTF-8
  bytes), and HL compares two Strings' pointers before calling
  `__string_equal`. Measured on HL (4M shuffled `get`s of 20k keys):
  `StringMap<Int>` 67 ms against 98 ms for the C `Map<String, Int>` (131
  against 122 ms when each lookup's String is a copy of the key's text), and
  `IntMap<Int>` 55-59 ms against 74 ms. Neither allocates on `get`.
  Stage B moves the built-in `Map` onto the same owner:
  2. `TypingSession.mapOwner` answers `HASH_MAP` for `String`, `Int` and
     nullary-enum keys, so every `Map` lowers through
     `IrMapLowering.lowerSpecialized*`, its values that are not scalars or
     value classes held as `runtime.SharedReference`
     (`RuntimeType.mapStoredValue`): one class per key for every map of
     references, so a shared generic body's `Map<String, T>` is its callers'
     map (no E1009). A box (a `Dynamic` number, a nullable scalar, an enum
     tag) is a shared reference there too: the map's arrays are its own, never
     a view. Done. Per body edit this costs more instructions than the C
     maps did: the per-build whole-program passes' string-keyed lookups
     (`FrontendPrunePhase.pruneModule`, `HashLinkBackendSession.notePlacedFiles`,
     `IrNameTable.over`, `HlLoweringView.factOf`,
     `FrontendLoweringPhase.publishFunctions`) take more instructions per
     operation than `maps.c`, and a one-entry map makes about twice its
     allocations. Gets and walks beat the C map in small programs.
  3. Done: the runtime map ABI is gone. `RuntimeType.mapName` and the
     `map_string_*`/`map_int_*` natives, the scalar and boxed paths of
     `IrMapLowering`, the interpreter's `InterpStringMap`, `WasmLinearMaps`,
     the Wasm GC map helpers and the runtime's `__map_*` primitives. What is
     left of them is the walk record (`__walk_*`, ADR 0029). The fork's string
     and int maps in `std/maps.c` stay for stock Haxe bytecode.
     `rejectMapStorageChange` (E1009) stays: a map of scalars passed where an
     erased owner expects a map of shared references is a different `HashMap`.
  4. Gates: self-compile time (the compiler is map-heavy), perf-guard, the full
     driver, Wasm parity and AOT.
  `ObjectMap` stays on `hl_obj_map` (HL) and a linear scan (Wasm) until there
  is an identity-hash intrinsic.
- **Fewer lookups.** String-map time is spread over about 80 classes; the
  lasting fix is identities as integers instead of names (ADR 0003 M3),
  staged in `docs/design/INTEGER_IDENTITIES.md`.
  Strings now cache their map hash (fork 36197c5), which cut 4%; it is a
  complement, not the fix.
- **IR type ids.** Types get ids, not interned values (payload enum values
  have no identity in Haxeon). Done: one process-wide `IrTypeIds`, lowering
  and reachability edges by the body's ids, server caches
  (`HlSymbolTable`, `HlRequestKeys`) and kept walk records by id, and step
  5's analysis side: provider subjects as types, the type-aware walk's
  provider table, created set and roots by id, escape-reach roots by id,
  `RuntimeAbi` global types kept by id. Left, only if a profile still shows
  hashing declaration types: the declarations themselves by id
  (`IrValue.type`, results, fields, native signatures;
  `docs/design/INTEGER_IDENTITIES.md`, "Types", step 5).
- **Per-function scratch.** Register allocation, SSA liveness, the lowering
  tables, IR building (`IrBuilderScratch`) and the inliner's splices
  (`IrBodyCallExpansion`) keep their storage across functions. What a function
  still allocates is mostly its output; left: a record per debug local and
  phis past the builder's pool of 128.
- **Cached compilation units** are ADR 0005 (parallel typing, IR passes, and
  HL lowering/relocation are landed).

Waiting on the user:

- **Project tools:** packages that provide commands, pinned per project, like
  .NET local tools. Design note: `docs/design/PROJECT_TOOLS.md` (`[commands]`
  in the providing package, `[tools]` in the project, each tool resolved as
  its own graph and locked, restore into a content-addressed cache built on
  `ToolArtifacts`, `haxeon tool run`, no shorthand, no sandbox in v1). Needs
  the user's go-ahead and answers to its open questions before step 1.
