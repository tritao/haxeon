# 45. Stackless `async` / `await` over `std.async.Future`

Date: 2026-12-19

## Status

Accepted / Implemented. Stage 1 (syntax, AST, formatter), Stage 2 (typing, stackless state-machine lowering, cancellation forwarding), and Stage 3 (hardening for `try`/`catch` across `await`, `defer`/`scoped var` cleanup across `await`/`Cancelled`/`Stopped`/exceptions, `try await` `Result` propagation, `switch` with `await`, recursive local `async` functions, and `AsyncScope`/`Timers`/`Future.race` interop) are implemented and verified across HL, `wasm32`, and `wasm-gc`.

## Context

Haxeon already ships a portable asynchronous runtime in `std.async`: `Future<T>`, `Promise<T>`, `Outcome<T>` (`Success(value)`, `Cancelled`, `Stopped`; `Failed(error)` came with stage 4), `AsyncScope`, `AsyncChannel<T>`, `Scheduler` (`TrampolineScheduler`, `WorkerPoolScheduler`), and `Timers`. RPC clients, HTTP exchanges, platform notifications, and scoped tasks all return `Future<T>`.

Composing multi-step async workflows directly with `future.onComplete(...)` callbacks requires manual state threading, makes error propagation (`try` on `Result`) and cleanup (`defer`, `scoped var`) awkward across asynchronous boundaries, and obscures control flow inside deeply nested closures.

Haxeon targets four backends — HashLink JIT, C AOT (`hlc`), `wasm32`, and `wasm-gc` — none of which provide portable stackful coroutines. Any language-level async mechanism must therefore be stackless and lower before backend code generation.

## Decision

1. **Contextual `async` modifier and explicit `await` prefix expression.**
   - `async` is a 100% contextual modifier on function declarations (module functions, class/struct/abstract/enum/interface methods, local functions) and function literals / arrow lambdas (`async function(...)`, `async (x) -> ...`, `async x -> ...`). It is never a reserved keyword: `package std.async;`, `import std.async.Future;`, and identifiers named `async` continue to parse unchanged.
   - `await expr` is a contextual prefix unary expression with the same precedence as `try` (`Propagate`) and `!` (`Not`): `await client.get(url)` awaits the call, `await a + await b` adds the awaited values, and `try await fetchResult()` propagates `Err` after awaiting. Keeping `await` contextual preserves existing declarations and calls such as `function await(...)` and `await(events, buffered)` without source breakage.
   - Every suspension point is written explicitly with `await`, matching Haxeon's explicit `try` propagation for `Result<T, E>` (ADR 0042) so suspension boundaries, cancellation points, and object-state invalidation remain visible at the call site.

2. **Stackless lowering to `std.async.Future<T>` + `Promise<T>` + `AsyncScope`/`Scheduler`.**
   - An `async` function with return type `Future<T>` (or inferred `Future<T>` from its return expressions) lowers in the compiler to a stackless state machine object allocated once per invocation, holding live locals across `await` points, an integer state tag, and an owned `Promise<T>`.
   - Calling an `async` function runs eagerly up to its first pending `await` (or completion) and returns `promise.future`. Each `await` subscribes via `future.onComplete(...)` and resumes the state machine's `step` method on settlement (or propagates `Cancelled` / `Stopped` outcomes and unwinds active `defer` / `scoped var` cleanups).
   - Structured concurrency and scheduling compose directly with `std.async.AsyncScope` and `std.async.Scheduler` without introducing a second runtime scheduler or hidden background thread pool.

3. **Zero backend changes.**
   - Because the state-machine transformation produces ordinary typed classes/closures and calls against `std.async.Future` and `std.async.Promise`, HashLink JIT, C AOT (`hlc`), `wasm32`, and `wasm-gc` require no new IR opcodes, VM primitives, or Wasm stack-switching extensions.

4. **Why Haxeon diverges from Haxe 5's `@:coroutine` / `IContinuation` design.**
   - Haxe 5 marks coroutines with `@:coroutine` metadata, suspends implicitly when calling another `@:coroutine` function without a call-site `await`, and exposes `haxe.coro.IContinuation` and `SuspensionResult` as a public ABI.
   - Haxeon diverges for four reasons:
     1. **Explicit suspension points:** In UI, game-loop, and RPC code, mutating shared state across a suspension point is a primary source of bugs. Writing `await` makes every yield point immediately auditable, consistent with explicit `try` for `Result`.
     2. **One public async currency:** Haxeon's stdlib, RPC layer, and platform bindings already standardize on `std.async.Future<T>` with built-in cooperative cancellation (`Outcome.Cancelled`, `Outcome.Stopped`, `AsyncScope`). Exposing `IContinuation` would split the ecosystem into two incompatible async protocols.
     3. **First-class syntax over metadata:** `async` / `await` is a core control-flow construct that participates in formatting, diagnostics, and IDE tooling without metadata boilerplate.
     4. **Encapsulated state-machine representation:** Keeping the generated state machine internal to the compiler allows future optimizations (e.g., fast-path synchronous completion without allocating a state object when all awaited futures are already settled) without breaking a public continuation interface.

## Rollout

- **Stage 1 (implemented):** ADR 0045, contextual `async` and `await` in the parser, `isAsync` on function/lambda AST nodes and `Await` expression node in `Ast` / `AstBody` / `CanonicalDigest` / AST walkers, formatter spacing support, and parser/formatter tests.
- **Stage 2 (implemented):** Type checking of `async` functions/lambdas and `await` expressions (`Future<T>` unwrapping, inferred return types, diagnostics) and stackless state-machine lowering (`AsyncLowerer`) to `Promise<T>` / `Future<T>`, cooperative cancellation forwarding, `if`/`while`/`do-while`/`for` state splitting, and `Outcome.Cancelled` / `Stopped` propagation.
- **Stage 3 (implemented):** Full exception-handler dispatch for `try`/`catch` spanning `await` points (including nested `try`/`catch`, `await` in `catch`, and rethrowing), runtime LIFO cleanup stack for `defer` and `scoped var` across `await`, loop `break`/`continue`, `return`, `throw` (original exception wins over cleanup errors), `Outcome.Cancelled`, and `Outcome.Stopped`, `try await` (`Result<T, E>` and `Result<Void, E>`) propagation, `switch` with `await` and pattern bindings, recursive local `async` functions, and `AsyncScope`/`Timers`/`Future.race` integration tests across HL, `wasm32`, and `wasm-gc`.
- **Stage 4 (implemented):** What an `async` function throws settles its future as `Outcome.Failed`, before or after its first `await`. The state that resumes from the `await` of a failed future throws the exception, under the handlers of the state that waited, so `try`/`catch`, `defer` and `scoped var` see it as in a synchronous call. Before, an exception after the first `await` escaped into the event loop and the future never settled. A failure that nothing observes is reported to the work's `Supervisor` or the `EventDriver` ([ASYNC.md](../reference/ASYNC.md#exceptions)).
- **Stage 5 (implemented):** The state machine is the future. A call that waits made a promise, a future, a state cell, a closure for the step, one for each `await`, and an array for each lifted local and for the callbacks: 21 objects for the smallest one. It makes one now, and a call that ends without waiting makes none beyond its answer ([below](#one-object-for-a-call-that-waits)).

## One object for a call that waits

`AsyncLowerer` rewrites the body into a step, a lambda over a `switch` on the state, as before. What it makes is no longer a `Promise` with callbacks around that lambda, but an object whose class is generated from the lambda:

- The environment of the step's closure extends `std.async.AsyncTask<T>`, which extends `Future<T>`, and the lambda is its `step` method. `$async.task(step)` lowers to the allocation of that environment. No closure is made, since `step` is called as a method.
- `AsyncFrame` lays the environment out. A lifted local is typed as a one-element array, so that flow analysis and closures within the body see a place that they can share. One that no closure uses becomes a field of the environment. One that a closure does, or whose type is a struct, stays an array.
- An `await` of a pending future calls `task.waitsFor(future)`, which keeps the task itself in the future (`Future.waiter`). Settling calls its `resume`.
- The step takes the task as the non-generic `FutureState`, and answers `Null<Outcome<T>>`: the outcome when the body ended, null while it waits. It touches no member of the task whose type has `T`, since `T` may still be open while an inferred body is typed, and the physical class of a generic owner depends on it.
- `tests/programs/async-zero-alloc.hx` holds what each kind of call allocates.
- The environment has a class id, unlike that of other closures, as `step` is dispatched on it.

- A generic function or method is lowered before its body is typed once with its type parameters as themselves (`BodyTyper.typeGenericBody`), and the elaboration pass maps the environment and its base like any other type. In an erased generic class the environment extends the declared `AsyncTask`. An unannotated `async` function's result counts as holding each type parameter where the specialization policy asks (`AstFunctions.infersFuture`), since only typing the body tells.

### Why `Future<T>` is a class

A struct `(state, value:T, core:Null<FutureCore<T>>)` would let a settled `Future<Int>` go without an object. We built one and did not ship it, for what generic structs do today:

- **The value is boxed all the same.** The instances of a generic struct share one layout, in which a field of type `T` is a reference ([STRUCTS.md](../design/STRUCTS.md)). `resolved(42)` boxes the `Int`, so the object the struct was to save comes back. `@:generic`, which would specialise it, is not allowed on a struct (E1024).
- **Keeping one costs more.** A `Null<Future<T>>` in a field or a static took 2.9 to 3.9 objects for each store, against none for the reference to a class. Servers, scopes and combinators keep futures so.
- **Wasm does not compile it.** An interface method that answers the generic struct fails validation: the fallback of its typed dispatch leaves no value on the stack for its one result. RPC service interfaces are full of such methods.

The first was the one that mattered, and it no longer holds: a generic struct now holds a number or a struct unboxed ([STRUCTS.md](../design/STRUCTS.md#generic-structs)). The other two have not been measured again. A change would be to the representation alone, as no program names it.

## Consequences

- Zero regressions on existing `std.async` imports/packages or existing user identifiers/functions named `async` or `await`.
- Portable async/await across HL JIT, C AOT, `wasm32`, and `wasm-gc` with no backend-specific code paths.
- Code shared with stock Haxe 4/5 cannot use `async`/`await` syntax directly and continues to gate Haxeon-only syntax behind `#if haxeon` when needed.
