# 41. Sound non-nullability in IR and at untrusted boundaries

Date: 2026-12-12

## Status

Accepted. Stages 1–3 landed. Stage 4 is partially landed: `warn` (`W1003`) and `Loose` checker modes are retired,
all `@:nullSafety(Off)` and redundant `@:nullSafety(Strict)` annotations across `src/`, `stdlib/`, and `packages/*` are
removed (gated by `no-null-safety-off`), and `src/haxeon.toml` now uses strict null safety (zero `nullSafety = "off"`
manifests remain in the repo). Retiring the manifest `"nullSafety"` key in favor of a single legacy-compat switch for
Haxelib packages remains open (see [Stage 4 audit](#stage-4-audit-2027-01-02)).

## Context

Haxeon now enables strict null safety by default on all Haxeon manifests (`PackageManifest`), and all of `src/`,
`stdlib/std/`, and `packages/*` type-check cleanly under `@:nullSafety(Strict)`.

Yet IR lowering erases `T` vs `Null<T>` for reference types: `String` and `Null<String>` both become `Bytes`; `Foo` and
`Null<Foo>` both become `Obj("Foo")`. As a result, the backends must re-derive non-nullability from scratch via
whole-program analysis (`IrNonNullFields` + `IrNonNullFacts`). Even after extending that analysis to fields, static
fields, arguments, returns, multi-block constructors, runtime natives, and `try`-bearing functions (cutting self-compile
HL `NullCheck`s from 71,711 to 50,704, -29.3%), ~50.7k `NullCheck`s remain in the compiler itself:

- `Array<T>` element reads (`ArrayGet`) cannot be proven non-null without whole-program alias analysis, even though
  [ADR 0030](0030-array-growth-needs-a-value.md) and [ADR 0031](0031-index-writes-stay-inside-the-array.md) already
  forbid uninitialized array holes;
- interface methods, closures, and polymorphic boundaries cannot have their arguments or returns proven by direct-call
  whole-program analysis alone;
- one reflective write (`Reflect.setField(dyn, key, val)`) or `Type.createEmptyInstance` can force conservative
  whole-program fallbacks.

At the same time, static null safety is only sound at run time if `null` cannot cross into a non-nullable slot through
the untrusted boundaries that bypass the typer.

## Decision

Non-nullability becomes a **sound, boundary-enforced property of the IR**, following the same boundary discipline Haxeon
uses for `Dynamic` and scalar closures, and eventually replaces the opt-in `nullSafety` toggle.

### 1. Seal the four untrusted runtime boundaries

[ADR 0030](0030-array-growth-needs-a-value.md) (`Array.resize` / `new Array(length)`) and
[ADR 0031](0031-index-writes-stay-inside-the-array.md) (out-of-bounds index writes) already prevent uninitialized holes
in typed arrays. Four remaining boundaries are sealed:

1. **`Type.createEmptyInstance(C)` (compile-time check in strict mode).**
   Under strict null safety (`Strict` / `StrictThreaded`), `Type.createEmptyInstance(C)` is a null-safety error (`E1005`,
   or `W1003` under `warn`) if `C` or any base class declares a stored instance field whose type has no natural default
   ([ADR 0030](0030-array-growth-needs-a-value.md): numbers, `Bool`, `Null<T>`, `Dynamic`, and non-enum abstracts over
   them). Classes whose fields all have natural defaults, and legacy (`Off`) code, continue to work.

2. **`Reflect.setField` and `Reflect.deleteField` (runtime boundary check).**
   In `IrObjectReflection`, writing `null` to a non-nullable class field via `Reflect.setField`, or resetting a
   non-nullable class field via `Reflect.deleteField`, throws a `RuntimeError` ([ADR 0033](0033-runtime-checks-throw-runtime-error.md))
   instead of storing `null` into the slot.

3. **`Dynamic` / `SafeCast` to a non-nullable reference type (runtime boundary check).**
   In strict-checked code, converting `Dynamic` (implicitly or via `cast`) to a non-nullable reference type `T` rejects
   `null` at the boundary with a `RuntimeError`. Casting to `Null<T>` continues to accept `null`. A generic body's conversion
   or cast of a `Dynamic` to a type that holds a type parameter (`Array<T>`) is checked in each body the elaboration pass
   makes; to a bare type parameter it cannot be, as one body serves `T = String` and `T = Null<String>`, so strict code may
   not write it implicitly (a null-safety error). An implicit conversion warns `W1009` where it is checked.

4. **Legacy (`nullSafety: off`) to strict calls and field writes (boundary check).**
   When an unchecked module calls a strict function's non-nullable parameter or writes a strict non-nullable field, the
   caller inserts a null check at the boundary.

   The non-nullable reference *result* of an unchecked function is not checked when strict code takes it: strict code may
   test it (`!= null`) or trap where it uses it. Instead, the IR stops trusting the places such a value can reach
   (`IrUncheckedNulls`, below).

#### Places unchecked code can reach

A `null` can go on from strict code into a parameter, result, field or static declared non-null, whose null checks the IR
would drop. Before inlining, `IrUncheckedNulls` follows possibly-null values through the whole program and clears the
declaration of each place one can arrive, so its checks stay and the program throws there instead of faulting. Nothing
else changes: no check is added at a call, and the `null` still arrives to be tested.

A body that is not checked (`@:nullSafety(Off)` or `warn`) carries `IrBody.UNCHECKED`. A specialization of a generic is
checked, and marked, as its declaration states, whichever module specializes it, whether the elaboration pass makes its
body or the typer types it again for its arguments ([GENERIC_TYPING_ONCE](../design/GENERIC_TYPING_ONCE.md)). In such a body these may be null:
a `null`, a parameter other than a method's receiver, a nullable field or static, an array, enum or structure element, a
native's result, and the result of any function that does not declare it non-null. From there values are followed through
direct, method and closure calls, results, fields and statics, in strict bodies too. A value proven non-null where it is
used carries nothing on, which covers the boundary check of an unchecked call of a strict function. A program with no
unchecked body is not analysed and keeps every declaration.

**Known gaps.**

- Values stored in arrays, maps and enums are not followed: a strict `Array<T>` that takes an unchecked result still has its
  reads trusted.
- `@:nullSafety(Off)` on an expression or statement inside a strict body does not mark the body.

### 2. Carry non-nullability into IR declarations

Once the boundaries above are sealed, strict-checked modules emit non-nullability directly on IR declarations (fields,
static fields, function parameters and returns, and `Array<T>` element types), verified by `IrVerifier`:

- `IrNonNullFacts` trusts declared non-null fields, globals, parameters, returns, and non-nullable `Array<T>` element
  reads directly, without waiting for whole-program rediscovery.
- `IrNonNullFacts` remains responsible for flow narrowing on genuinely nullable `Null<T>` values (`if (x != null)`,
  dominating dereferences, `try` blocks).
- `IrNonNullFields` remains useful for legacy (`Off`) modules and for `Null<T>` fields/parameters that happen never to
  hold `null` in a closed program.

### 3. Retire the `nullSafety` toggle (post-ADR 0006)

Once all Haxeon code is converted and [ADR 0006](0006-haxeon-only-compiler-source.md) removes stock-Haxe compatibility
from the compiler itself, sound non-nullability becomes unconditional in Haxeon (the Dart 3 / Kotlin / Swift model):

- remove `@:nullSafety(Off|Loose|Strict)` annotations across `src/`, `stdlib/`, and `packages/*`;
- remove the `"nullSafety"` manifest setting and `Loose` mode;
- keep only a single legacy-compat mode for Haxelib packages, enforced at the legacy-to-Haxeon boundary.

## Staged rollout

1. **Stage 1 (landed):** maximize `IrNonNullFields` / `IrNonNullFacts` coverage (fields, globals, args, returns,
   multi-block constructors, runtime natives, `try`-bearing flow; -29.3% HL `NullCheck`s).
2. **Stage 2 (this ADR's first slices):** seal the four boundaries one by one (`Type.createEmptyInstance`,
   `Reflect.setField`/`deleteField`, `Dynamic` → non-null `SafeCast`, legacy → strict calls), each with targeted tests
   and zero regressions on self-compile and package builds.
3. **Stage 3:** add `nonNull` metadata to IR declarations + `IrVerifier` checks and wire it into `IrNonNullFacts`.
4. **Stage 4 (post-ADR 0006):** delete the `nullSafety` toggle and `@:nullSafety(...)` boilerplate.

## Stage 4 audit (2027-01-02)

Stage 4 deletes the toggle and its annotations. It does not retire an IR pass, and the audit below found none that the
declarations make redundant.

**What each source of non-nullness removes.** The compiler compiling itself (HL, release, `--ir-census`; one frozen
source tree at `1a0116179`, one compiler with parts of `IrNonNullFields` switched off):

| `IrNonNullFields` | `NullCheck` | HL bytes |
|---|---:|---:|
| As built: declarations and whole-program inference | 27,083 | 12,154,196 |
| Declarations only, no inference | 43,139 | 12,185,631 |
| Inference only, declarations ignored | 49,043 | 12,192,559 |
| Neither (`IrNonNullFacts` flow facts only) | 99,378 | 12,258,188 |

`ToDyn` (964) and `SafeCast` (4,383) are the same in all four.

Inference switched off for one kind of place at a time:

| Inference off for | `NullCheck` | Added |
|---|---:|---:|
| Fields | 33,946 | 6,863 |
| Arguments | 30,842 | 3,759 |
| Returns | 33,362 | 6,279 |
| Statics | 27,083 | 0 |

So the declared types do not replace the analysis: 16,056 checks, 37% of what declarations alone leave, fall only to
inference, mostly on `Null<T>` places that never hold `null` in the closed program. Static inference adds nothing to a
strict program (the same 441 of 532 statics are proven either way), but it is kept: with declarations ignored, which is
what unchecked code gets, it still proves 436 of them.

The other passes have their own jobs, which no declaration does: `IrNonNullFacts` is the flow analysis every backend
reads the declarations through; `IrUncheckedNulls` withdraws declarations unchecked code can break; `IrStaticNullChecks`
traps a static read before initialization has set it, which a declared type does not prevent; and
`IrWholeProgramNullFold` folds reads of places that are only ever `null`, the opposite fact. All are kept unchanged.

**Two propagation gaps fixed during the audit.**

- `IrNullableScalarFlow` (in-place rewrites, forwarding adapters, and split specializations) and
  `IrOptionalFieldStorage.specializeMethod` previously masked `nonNullMask` down to `IrBody.FUNCTION_MARKS`, dropping
  declared `NON_NULL_RETURN` and `NON_NULL_ARGUMENTS` bits on every rewritten function. Preserving (and remapping across
  split arguments) `nonNullMask` on the same self-compile sources cut emitted HL `NullCheck`s by 649 (`27,085` →
  `26,436`, -2.4%) and HL size by 2,284 bytes (`12,156,253` → `12,153,969`), raising proven non-null places to `10,639`
  fields (+92), `8,059` returns (+206), and `12,653` arguments (+739 across +184 functions).
- `WasmFunctionLower` previously passed only `IrNonNullFields.fieldsOfId` to `IrNonNullFacts.analyzeBody`, omitting
  `argumentsOf`, `returnsNonNullId`, and `isNonNullGlobalId`. Wiring all four (and digesting `IrNonNullFields` in
  `WasmUnitCache` so warm edits stay sound under `--check-reuse`) cuts `perf-guard --only=codegen` Wasm-GC total bytes
  by 176 bytes (`29,139` → `28,963`, -2.0% vs baseline).

**Stage 4 status (2027-01-02).**
- **Landed:** `warn` (`W1003`) and `Loose` checker modes are retired (`NullSafetyMode` has only `Off`, `Strict`, and
  `StrictThreaded`; `"warn"` and `"loose"` are manifest errors, while legacy `@:nullSafety(Loose)` and
  `--macro nullSafety(..., Loose)` spellings upgrade to `Strict`). All `@:nullSafety(Off)` and redundant
  `@:nullSafety(Strict)` annotations across `src/`, `stdlib/`, and `packages/*` are removed (`no-null-safety-off` is
  gated in CI). `src/haxeon.toml` (which `haxeon check`, `haxeon lint`, and the language server type the compiler's
  sources by) now defaults to strict null safety, leaving zero `nullSafety = "off"` manifests in the repository, and
  `WebLspMain` now emits an explicit `Off` rule rather than `[]` when the web playground requests `off`.
- **Remaining:** designing the single legacy-compat switch for Haxelib packages (and how `"strict-threaded"` is
  expressed) so the manifest `"nullSafety"` toggle can be retired without breaking Haxelib compatibility or
  multi-threaded strictness.

## Consequences

- Strict null safety becomes genuinely sound at run time, not just a static lint: failures happen at the untrusted
  boundary (`Reflect.setField`, `Dynamic` cast, `Type.createEmptyInstance`) rather than far away on a later dereference.
- HL JIT, HL/C AOT, and Wasm all drop redundant `NullCheck`s on non-nullable fields, parameters, returns, and `Array<T>`
  elements without extra whole-program analysis cost.
- Legacy Haxe / Haxelib code keeps working under legacy-compat mode, paying boundary checks only where it crosses into
  sound Haxeon code.
