# 28. Inlining a call of a closure made in the same body

Date: 2026-12-05

## Status

Accepted and implemented. It is the follow-up [ADR 0015](0015-non-escaping-closures-and-owned-storage.md) names in place
of frame-allocated closures ("Not pursued"), and inlining that enables a rewrite in the sense of
[ADR 0026](0026-debugging-optimized-and-aot-builds.md) decision 3. "As built" below says where it differs from the
decision and what it measured.

## Context

ADR 0015's census of the UI explorer soak found closures and their environments to be about a tenth of allocations by
count, about 214 a frame, and more than half of the environments to be lambdas passed to `BuildContext.withScope` and
`withStyleParent`. The UI calls the two in 127 places. Both have the same shape:

```haxe
public function withStyleParent<T>(parent:ComputedStyle, build:Void->T):T {
    var previous = styleParent;
    styleParent = parent;
    defer styleParent = previous;
    return build();
}
```

The lambda is borrowed (ADR 0015 item 1): it is called once and never kept. Inlining the call should leave neither the
closure nor its environment, but each of three steps stops it today:

1. **A cleanup region blocks inlining.** `defer` lowers to a `try` region (`lowerCleanupRegion`), and `IrInliner.fits`
   refuses any callee with `BeginTry`, `EndTry` or `Catch`. So `withScope` and `withStyleParent` are never inlined,
   whatever their size. Entering a `try` on HashLink also allocates, so each call costs a third allocation besides the
   closure and its environment.
2. **A call of a known closure stays an indirect call.** Once the carrier is inlined, its `build()` is a `CallClosure`
   whose operand is the `InstanceClosure` the caller just made. The inliner considers only `Call`, so the lambda's body
   is not inlined, and the closure stays live.
3. **An environment is an ordinary object.** Scalar replacement removes only value-type records (`ValueInit` of an
   `isValue` object). An environment that is only made, written and read through its fields stays allocated even when
   nothing lets it out.

The same holds for every Haxeon program that passes a lambda to a small function that calls it, such as
`Result.map`, `mapErr` and `andThen`. The compiler is one of those programs.

## Decision

1. **The inliner splices a callee with cleanup regions.** An expanded callee's `try` regions nest inside the caller's
   at the call, as the generator nests them for source code: the callee's handlers become blocks of the caller, its
   `BeginTry`/`EndTry` keep their pairing, and an exception the callee rethrows reaches the caller's innermost handler.
   The block and instruction budgets apply as today. Straight-line splicing stays for callees without regions; one with
   regions takes the branching expansion (`IrBodyCallExpansion.expand`).

2. **A cleanup region with no call that can throw is no region.** After inlining, a `try` around rows that cannot throw
   (field gets and sets, loads, stores, arithmetic on known types) is removed and its cleanup runs once, on the normal
   path. This removes the `try` of a `withScope` whose lambda's body was inlined and cannot throw, and with it the
   allocation of entering it. A region whose body still holds a call that may throw keeps it.

3. **A call of a closure made in the same body becomes a direct call.** When a `CallClosure`'s operand resolves to a
   `StaticClosure` or `InstanceClosure` of this body, through aliases and phis whose inputs are all the same closure,
   the call becomes a `Call` of the target, with the environment as its first argument for an instance closure. The
   inliner then considers it like any other call. A lambda's function whose only reference is the closure made here is
   moved rather than copied: inlining it does not grow the program, so its size is measured against
   `MaxFunctionInstructions` only, not the callee budgets.

4. **Scalar replacement takes environments that do not escape.** A `NewObject` of a closure environment class whose
   every use is a field get or a field set of its own fields (after 3, the inlined lambda reads its captures that way)
   is replaced field by field, as value records are. An environment that still reaches a call, a store, a return or a
   closure stays allocated. Captured cells (`CaptureCellLocal`) follow the same rule: a cell only read and written
   through its field becomes a variable. Ordinary objects other than environments are not in this decision; they
   carry identity a program may observe, and environments do not.

5. **Each inlined call is recorded as rewrite-enabling** (ADR 0026 decision 3): steps 1 to 4 remove an allocation, so
   in an optimized AOT build this inlining stays in the IR rather than being left to the C compiler. The inlined rows
   keep the lambda's and the carrier's source positions, so breakpoints in the lambda's body bind, and stepping follows
   it; the inline-frames record of ADR 0026 decision 4 shows the carrier and the lambda as frames once it exists.

6. **No new syntax, annotation or rule.** What a program means does not change; only what it allocates does. `inline`
   on a carrier stays a hint for the budget, not a requirement.

## Gates

- The UI explorer soak's allocation census: closures and environments made under `withScope` and `withStyleParent`
  leave it, and allocations per frame fall by about the census's share.
- The compiler's test driver, the IR verifier on every build, the Wasm parity run (Wasm lowers the same IR), and the
  HL debug-metadata and hot-reload suites for the positions of inlined rows.
- Targeted programs, checked against stock Haxe for output: an exception thrown in an inlined lambda runs the carrier's
  `defer` and reaches the caller's handler; a closure stored after it is called stays allocated; a captured variable
  written in the lambda is seen by the caller after the call; a lambda passed twice to the same carrier.
- Self-compile and perf-guard: the compiler is a user too, so its own allocations and instructions are measured, and
  every raised metric needs its reason.

## Consequences

- Passing a lambda to a small borrowing function costs nothing at run time in builds with IR inlining, which makes the
  borrowed-closure style ADR 0015 checks also the cheap one. The UI keeps `withScope` as it is.
- The inliner learns exception regions, which also opens inlining for other small functions with `defer`, `try` or a
  scoped disposal.
- Builds without IR inlining (`--no-inline`, and the development mode ADR 0026 proposes) keep the three allocations.
  Their behaviour is the same; their allocation counts are not, so measurements are taken on builds that inline.

## Alternatives considered

- **Frame-allocated closures** (ADR 0015 item 1's backend step): rejected there. They remove the heap allocation but
  keep the closure, its environment and the indirect call, need storage rules and work on each target, and do nothing
  on Wasm GC.
- **Writing the carriers without a lambda** (an explicit enter and leave pair at each of the 127 call sites): it moves
  the restore into every caller, where an early return or a throw can skip it, which is what `defer` exists to prevent.
- **A macro-like `inline` that always expands**: it guarantees the expansion but gives a language rule where an
  optimization suffices, and steps 2 to 4 are needed after it anyway.
- **General escape analysis for every object**: wider than the measured need; environments carry no identity, so they
  can be replaced without the analysis of what a program may observe.

## As built

Known closures were already called directly and inlined, and their environments replaced, before this work (decisions 3
and 4 in their first form). What was missing:

- **Regions.** `IrInliner.fits` takes a callee with a `try` region when it is `inline`, a lambda, or calls a closure
  parameter it is given: the last is the carrier case, which removes the closure and its environment. Any other callee
  with a region stays a call, as the caller would only gain a handler, which costs HashLink's JIT registers.
- **Dead regions** (`IrDeadTryRegions`). Decision 2's "cannot throw" is a list: constants, arithmetic without division,
  comparisons, statics, and a field access or receiver check of a value `IrNonNullFacts` proves non-null. A receiver that
  may be null keeps the region, as it throws where the `defer` has work to do. Constant branches are folded first
  (`IrSccp`), so a guard's `throw` that no run reaches does not keep it. Folding can leave a region that only throws,
  whose after block the verifier's graph does not reach, so `IrUnreachableBlocks` takes no phi input from such a block.
- **Lambdas.** A lambda gets the budget of an `inline` function and may be spliced with its branches, but only where the
  call is the closure's single use, so that it moves (`IrInliner.fitsCopied` covers the rest). Giving it to every call
  copied lambdas: on a self-compile 390 fewer functions but 300 more `OCallClosure`. There is no whole-program
  "only reference" test, which an incremental build could not keep.
- **Null tests.** `build == null` of a carrier's guard, as `BuildContext.withStyleParent` has, is folded before closures
  are dropped; it kept the closure and its environment otherwise.
- **`@:noInline`** is honored: `TypedFunction.isInline` carries it to `IrBody.NO_INLINE`, and the IR inliner takes no
  such function. On Wasm, inlining was also what removed the box a struct receiver is passed in, so a `@:noGc`
  function calling a `@:noInline` struct method can now be rejected there, as `--no-inline` already rejects it.

Decision 5 needs nothing new: a call made direct from a closure is not left to the C compiler
(`IrInlineBudget.leftToC`), so optimized AOT builds inline it too. Captured cells are replaced with the environment.
Environments of closures that escape are kept.

A lambda that can throw keeps the carrier's region, and with it the allocation of entering a `try` on HashLink; its
closure and environment are still gone.

## Measurements

HashLink release build, the carriers as `BuildContext.withStyleParent` (guard and `defer`) and
`CommandRegistry.withScope` write them, each called with a lambda that captures and cannot throw, ten million calls:

| carrier | allocations per call | ns per call |
|---|---|---|
| `withStyleParent`, before | 2 | 140 to 340 |
| `withStyleParent`, after | 0 | 6 to 12 |
| `withScope`, before | 2 | 120 to 380 |
| `withScope`, after | 0 | 1 to 5 |

Self-compile, the same sources compiled by a compiler built with and without this change:

| | before | after |
|---|---|---|
| module bytes | 12 229 057 | 12 196 249 |
| functions | 28 592 | 28 294 |
| instructions | 1 838 381 | 1 832 309 |
| `ONew` | 26 604 | 26 530 |
| `OCallClosure` | 4 195 | 4 171 |
| `OInstanceClosure` | 4 114 | 4 093 |
| allocations while compiling itself, one core | 6 620 456 | 6 620 456 |

The compiler's own allocations do not move: it has no hot path of this shape. The UI explorer soak census (the first
gate) has not been run.

`ClosureInliningMain` holds the zero-allocation cases and `tests/programs/closure-inlining-defer.hx` what a program means
either way.
