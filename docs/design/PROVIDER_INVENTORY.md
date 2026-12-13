# ADR 0003 section 13, step 1: provider inventory (design only, no behavior change)

Source: branch `warm-rebuild-reuse` at a2e2ae45, read against ADR 0003 section 13 (commit 4101f3f6). Method: every generated-function name prefix
(`static inline final ... = "$..."`) and every place that recognizes one, then who generates it and which pass or call consumes it.

## Result in one paragraph

There is no provider table today. The knowledge "this generated function serves (type, operation)" exists in three forms: (1) the generated
name itself (prefix plus a type key, usually a hash of `SemanticSignature.type(T)`), (2) a hand-kept prefix list in the code that needs to know
whether a function is a helper, repeated in at least five places (`FrontendCompilation.generatedHelpersStillCalled`, `WasmScalarAbi` line 75,
`IrScalarArguments` lines 39-50 and 535, `IrOptionalScalarFlow` 270, plus `EnumEqualityGenerator.isEqualityName` and
`HashGenerator.isHashName`), and (3) dispatcher passes that rediscover their helpers by scanning `program.functions` for the prefix
(`IrValueDynamicDispatch`, `IrEnumDynamicDispatch`, `IrTypedDispatch`). A reachability walk cannot use (1) or (2) without becoming the
fourth copy of the list, which is exactly what the section 13 decision rules out.

## Generators, by what the helper serves

Columns: generator (file), name form, serves (type, operation), consumer (who calls or discovers it), when it is generated.

### Typing time (`compiler.types.typing`, generated while typing a body or the program)

| Generator | Name | Serves (type, operation) | Consumer | Edge into the IR today |
| --- | --- | --- | --- | --- |
| `EnumEqualityGenerator` | `$enum-equals:<sha(T)>`, `$enum-reflect-equals:<sha(T)>` | (enum T, equality; reflective equality) | direct call from `==` in BodyTyper/CallResolver/DeclaredConformance; `IrEnumDynamicDispatch` scans by prefix and builds the dynamic dispatcher over all of them | direct call when `==` is typed on T; none for the dynamic path (the dispatcher is added later) |
| `EnumDynamicBox` | `$enum-dynamic-box:<T>`, `$enum-dynamic-view:<T>:<b64>` | (enum T, box to Dynamic; view as T) | `ConversionResolver` emits the call; `IrEnumDynamicDispatch` rewrites the box call into a dispatcher entry | direct call at the conversion |
| `EnumConformanceMethods` | `$enum-custom:<method>:<sha(T)>` | (enum T, user-declared conformance method: equals/hash/compare as declared) | called from `EnumEqualityGenerator` bodies | direct call from the generated equality |
| `HashGenerator` | `$hash$value$equality:<sha(T)>` | (value struct T, hash) | direct call from Map/Set key code in BodyTyper/CallResolver; kept alive by name in `generatedHelpersStillCalled` | direct call |
| `ValueEqualityGenerator` | `$value$equality:<sha(T)>` | (value struct T, equality) | direct call from `==`; `IrValueDynamicDispatch` finds each struct's declared `Equals` to build `$value-dynamic-equal` | direct call; none for the dynamic boundary (dispatcher added later) |
| `WireCodecGenerator` | `$wire:encode/decode/value-encode/value-decode:<T>`, `$wire:map-{int,string,enum}-compare[:..]`, `$json:encode/decode/value-*:<T>` | (T, wire/JSON encode; decode; map-key compare for the key type) | direct call from the codec call sites; nested codecs call each other | direct calls (including between codecs) |
| `KeyPathTyping` | `$keypath.<..>`, `$keypath.literal:<..>` | (root type, key path accessor) | direct call from the key-path expression | direct call |
| `IrGenericOwnerErasure` (also IR) | `$generic-erased:`, `$generic-type-test:`, `$generic-method-reference:` (requests: the stage reads the owner and member from the name a call names; the helpers it makes declare `GenericErased`/`GenericTypeTest`) | (generic owner T, erased call; type test; method reference) | direct calls produced during erasure; `$generic:` bodies call them | direct call |
| `ConversionResolver` | `$iteration-adapter:<ctx>:<id>:<field>` | (iterable type, iteration protocol adapter) | direct call at the conversion | direct call |
| `LambdaName` | `$lambda:`, `$lambda-env:` | (closure) | closure value | closure edge, already walked |
| `ReceiverMutationInference` | `$receiver-readonly:<..>` | analysis marker on a method, not a helper | purity analysis | none |

### IR generation and IR passes (`compiler.ir`), introduced after typing

| Generator | Name | Serves (type, operation) | Consumer | Edge into the IR today |
| --- | --- | --- | --- | --- |
| `IrEnumDynamicDispatch` | `$enum-dynamic-box:`/`-view:`, `-unbox:`, `-test:` and the `$enum-dynamic-equal`/`-reflect` dispatchers (linkage only: each declares its kind, `EnumDynamicBox(T, view)` as T's `BoxDynamic`/`ViewDynamic`, `EnumDynamicUnbox(T)` as its `DynamicUnbox`, `EnumDynamicTest(T, exact)`, `EnumDynamicEquality(reflective)`); finds the equalities and prunes the reflective ones nothing reaches by their `EnumEquality` kind | (enum T, dynamic box/view/test/unbox; equality over all boxed enums) | rewritten call sites | dispatcher references every helper it was built from: this is where the missing edge is (helper to dispatcher) |
| `IrValueDynamicDispatch` | `$value-dynamic-equal` dispatcher | (all value structs, dynamic equality) | `__dynamic_equal` calls rewritten to it | dispatcher references each struct's declared `Equals` helper |
| `IrTypedDispatch` | `$typed-dispatch:`, `$typed-dispatch-entry:` (requests: the stage reads the contract and method from the dispatcher's name; dispatchers and entries declare `DynamicDispatch`/`TypedDispatchEntry`, an entry's detail its dispatcher, which the method tables read, also through a copy in another ABI) | (interface I method m, dispatch over implementors; adapter entry) | call sites of typed interface methods | dispatcher references implementor methods |
| `IrInlineEnumCaseAccess` | `$inline-enum:helper:<..>` (linkage only: a case helper declares `InlineEnumCase(T, role)`, its operation `inline-enum-helper:<role>`; the escapes declare `inline-enum-helper:box`/`unbox`) | (inline enum T, construct/payload read/null value/case index/null test; box and unbox at an escape) | `IrInlineEnumLowering` call sites | direct call |
| `IrValueInterfaceBoxes` | `$value-interface-box:`, `$value-interface-unbox:`, `-cast:`, `-type-test:` (linkage only: each declares its operation; the box object is still recognized by its name) | (value type T, box method; unbox; interface cast; type test) | conversion sites | direct call |
| `IrOptionalValueFlow` | `$optional-value:copy/box/unbox:` (each declares `OptionalCopy`/`OptionalBox`/`OptionalUnbox` of T; the names are requests: a call names the helper before it exists, and the flow reads T back from it) | (optional value T, copy; box; unbox) | rewritten sites | direct call |
| `IrOptionalFieldStorage` | `$optional-field:get:`/`set:`, `:place-get:`/`:place-set:`, `:method:` (linkage only: each declares `OptionalField(owner, field, path, role)`, its operation `optional-field-helper:<role>:<place>`; the `$optional-place:copy:` and `$optional-field:method:` requests are parsed) | (class field of optional value type, read/write whole; place read/write; method run on a place) | rewritten sites | direct call |
| `IrOptionalScalarFlow` | `$optional-scalar:<fn>` clones (declare `OptionalScalar(f)`), `$optional-components:` wrapper objects (recognized by name) | (function f with optional scalar arguments, scalar-argument clone) | rewritten call sites | direct call to the clone |
| `IrNullableScalarFlow`, `IrNullableScalarFields` | `$nullable-scalar:require/equal/make/payload:`, `$nullable-scalar-normalize:`, `$nullable-scalar:split:<fn>` (linkage only: each helper declares `NullableScalar(T, role)`, its operation `nullable-scalar-helper:<role>`; a specialization declares `NullableScalarArguments(scalarAbi)`) | (nullable scalar T, require; equality; make; payload; width normalizer; argument clone) | rewritten sites | direct call |
| `IrScalarArguments` | `$scalar-arguments:<fn>` (linkage only: a clone declares `ScalarArguments(f, kind of f)`) | (function f, scalar-argument ABI clone) | rewritten call sites and closures | direct call |
| `IrScalarClosures` | scalar closure entry points | (closure type, scalar entry) | closure creation | closure edge |
| `IrCheckedDynamicCasts` | `$checked-dynamic-cast:<T>` (linkage only: declares `CheckedCast` of T) | (T, checked cast from Dynamic) | cast sites; a value array's checked removal, by declaration | direct call |
| `IrValueArrayElements`, `IrValueArraySlotHelpers`, `IrValueArrayPlaceMethods`, `IrValueArrayFactory`, `IrValueArrayBridge` | `$value-array:element:`, `$value-array-slot:`, `$value-array:method:`, `:allocate:`, `:bridge:` (linkage only: each declares its operation) | (value array of T, element get/set/push/…; slot; place read/write; place method; allocate/retype; Dynamic bridge) | rewritten sites | direct call |
| `IrValueLaneRuntime` | `$lane-runtime:<..>`, `$lane-storage:<..>` natives (linkage only: each function declares `ValueLaneRuntime(role)`, each native is found by its runtime symbol) | (lane-carried value, runtime helpers; storage primitives) | lowered ops | direct call |
| `IrReceiverCheck`, `IrReferenceIdentity` | `$receiver:check`, `$reference:same` (intrinsics: the symbol declares its `IrIntrinsic`) | (any class, receiver null check; reference identity) | rewritten sites | intrinsic call |

### Not generated functions, but type-dispatched all the same

| What | Where | Serves | Edge today |
| --- | --- | --- | --- |
| `toString` of a class | `IrReachability.withGeneratedRuntimeRoots`: once the `__std_string` native is used, every class's `__string` method is a root | (class T, dynamic stringification) | a root rule keyed by a native symbol, in the walker |
| Native-declared dependencies | `native.generatedFunctionDependencies` | (native n, functions its lowering calls) | declared on the native, followed by the walker (this is the right shape) |
| Reflection field access | `IrProgramAssembler.reflectableObjectsFrom`, `reflectable` table; `keepLiveClasses` rule in the walker (a mentioned class keeps all its methods) | (class T, field/method by name) | class-granular rule in the walker |
| Hash and compare for string/int keys | runtime natives (`hl_hash_*`) | none (natives) | none |
| Wasm-only helpers | `WasmScalarAbi` `$wasm:scalar-result:`, `WasmScalarClosureEscapes` `$wasm:closure-restore-call:`, `WasmDynamicCalls`, `WasmGcDynamicArrays`, `WasmFlattenValueFields` | backend-internal | made after the shared prune, so not subject to it |

## What the table must hold

A row is `(type key, operation) -> function name`, registered by the generator at the moment it creates the function, where the type key is the
same `SemanticSignature.type(T)` string the name hashes today. Operations needed to cover the inventory:

`equals`, `reflect-equals`, `custom-method(name)` (enum conformance; a generic method adds its type arguments, `custom-method(map<Int>)`), `hash`, `box-dynamic`, `view-dynamic`, `dynamic-test`, `dynamic-unbox`,
`wire-encode`, `wire-decode`, `json-encode`, `json-decode`, `map-key-compare`, `keypath`, `typed-dispatch-entry(I, method)`, `inline-enum-helper`,
`interface-box`, `interface-unbox`, `optional-copy`, `optional-box`, `optional-unbox`, `optional-field-copy`, `scalar-clone(f)`, `checked-cast`,
`value-array-get` (and the other element boundaries), `value-array-slot`, `generic-type-test`, `iteration-adapter`.

Two of these are not "helper for T" but "clone of function f" (`scalar-clone`, optional-scalar, nullable-scalar arguments): they are keyed by the
original function and reached by the walk as ordinary call edges once the pass that creates them runs. They do not need a provider row; they need
the invariant of decision 4 (a pass may only introduce calls to reachable functions or functions it creates).

## Dispatchers: the (type, op) to "used at a dynamic site" edge

Three passes build a dispatcher over every helper of a family: `IrEnumDynamicDispatch` (equals, reflect-equals, box, view, unbox, type test),
`IrValueDynamicDispatch` (value equality at `__dynamic_equal`), `IrTypedDispatch` (interface entries). Section 13 makes the dispatcher
reference only the providers whose type is created and whose operation is used at a reachable dynamic site. The "operation is used" signals today are:
a call to `__dynamic_equal` (value equality), a call whose name starts with `$enum-dynamic-box:`/`-view:` (enum box/view), the `__std_string`
native (toString), and for interfaces the typed-interface call sites. Each should become a use recorded by the code that emits the dynamic site,
not a prefix scan.

## Prefix lists to delete once the table exists

1. `FrontendCompilation.generatedHelpersStillCalled` (typing-time liveness of generated helpers): 7 prefixes.
2. `WasmScalarAbi` line 75: about 12 prefixes deciding which `$` functions take part in the scalar ABI.
3. `IrScalarArguments` lines 39-50 and 535.
4. `IrOptionalScalarFlow` line 270.
5. `EnumEqualityGenerator.isEqualityName`, `HashGenerator.isHashName`.
6. The prefix scans in `IrEnumDynamicDispatch` (lines 22, 104) and `IrValueDynamicDispatch`.
Some of these answer "is this a helper the pass must skip", which a provider row (function name to (type, op)) answers directly; others answer "which
functions does the dispatcher cover", which the table iterates by operation.

## Proposed first commit (no behavior change)

`IrProgram.providers: Map<(typeKey, operation), functionName>` plus `IrProgram.helperFunctions` (name to row), filled by the generators listed
under "Typing time" and "IR generation and passes" at creation, with a check-mode assertion that every function whose name starts with `$` is either
in the table, a clone/lambda/adapter, or listed as exempt. Nothing reads the table in this commit except the assertion, so output is byte-identical;
the assertion finds any generator this inventory missed. Persisting it: the table is part of the pipeline snapshot, and `generatedHelpersStillCalled`
already reads per-module typed functions, so the typing-time rows are stored in the module's units (`ModuleUnits`) beside the function.
