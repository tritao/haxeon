# 22. Inline generic enum instances, so a `Result` allocates nothing

Date: 2026-12-03

## Status

Accepted. Steps 1 and 2 of the order are implemented, and of step 3 class and interface calls and string conversion. It
decides blocker E8 of
[STRUCTS.md](../design/STRUCTS.md#source-inline-enum-activation-remaining-blockers), which is stage 7 of the
[error model](../design/ERROR_MODEL.md#stages).

## Context

`Result<T, E>` is the error channel for failures a caller handles ([error model](../design/ERROR_MODEL.md)): must-use,
propagated with prefix `try`, converted with `mapErr`. It is an ordinary generic payload enum, and a generic enum is
always boxed, so every `Ok` and every `Err` is a heap object. Measured on HashLink with inlining on, 100,000 calls of
each kind:

| Returned from a call | Bytes per call |
|---|---:|
| `Result<Int, Failure>`, `Ok` | 16 |
| `Result<Int, Failure>`, `Err(Negative)` (a payload-free error case) | 24 |
| One `try` level, then `Ok` again | 32 |
| `Result<Int, Failure>`, inlined callee switched on at once | 16 |
| A non-generic payload enum with the same cases | 0 |
| A `struct` with the same fields | 0 |
| A `try`/`catch` entered without a throw | 0 |

Non-generic payload enums already avoid the allocation. The first source inline subset (STRUCTS.md, "First source inline
subset") gives an eligible non-generic enum a tag, scalar-word and reference-slot layout that travels through locals,
arguments, results, fields and arrays; the planner, case access, equality, logical array storage and the IR verifier's
escape checks exist. Its eligibility excludes concrete generic enum instances (E8), and `Result` is generic, so the type
the language asks every fallible API to return is the one payload enum that always allocates.

Generic functions already keep a concrete type argument wherever it appears inside an applied type
([GENERIC_SPECIALIZATION.md](../internals/GENERIC_SPECIALIZATION.md), the `layout` policy), so a function over
`Result<T, E>` is specialized per concrete `T` and `E` already. What is missing is a layout per concrete instance and an
eligibility decision per instance.

The question came up as whether Swift-style typed throws would avoid the cost. Swift returns a typed error through a
separate return slot, so its success path allocates nothing and a small error is not boxed. That is a representation, not
a syntax: the same result comes from returning `Result` by value.

## Decision

1. **No typed throws.** `Result` stays the one channel for handled failures and exceptions stay for bugs. The call site
   already says where a failure propagates (`try`), the error type is checked (`E` must match, `mapErr` converts), and a
   `Result` is a value a caller can store, collect or pass on, which a thrown error is not. A second channel would make
   every API choose between them.
2. **No new declaration form.** A generic enum instance is inline or boxed by the existing classification, as a
   non-generic enum is: no `struct enum`, no `@:value`, and no special case for `Result` in the compiler. The allocation
   strategy stays unobservable to the program, as STRUCTS.md requires; `IrInlineEnumEligibility.reasons` says why an
   instance stays boxed, and allocation tests guard the cases that must not.
3. **Each concrete instance is its own layout.** `Result<Int, Failure>` and `Result<String, IoError>` are planned from
   their substituted payload types with the existing tag, scalar-word and reference-slot rules, including the
   by-value-recursion and disproportionate-case exclusions. Two instances whose substituted layouts are identical may share
   generated helpers; they remain different nominal types for descriptors, reflection and equality.
4. **Eligibility is decided per instance.** One `Result<Dynamic, String>` crossing a Dynamic boundary in a tool keeps that
   instance boxed; it does not box every `Result` in the program. Within an instance the whole-instance rule of the first
   subset holds: there is no per-call boxing fallback, and an unsupported use keeps the whole instance boxed.
5. **Generic code uses the instance layout through specialization.** A function or enum method mentioning `Result<T, E>`
   (`map<U>`, `andThen`, a generic helper) is specialized by the `layout` policy, so its body sees the concrete instance.
   Where a type parameter stays erased (a `shape`-shared body, `Dynamic`), the value is that instance's escape and is boxed
   through its canonical descriptor, as STRUCTS.md describes for erased boxed enums.
6. **`try` lowers to a tag test.** On an inline instance, `try e` reads the tag, takes the `Ok` lanes, or builds the
   enclosing function's `Err` packet from the `E` lanes and returns it. Converting between `Result<T, E>` and
   `Result<U, E>` copies the error lanes; nothing is allocated.

## Order

1. Instance-keyed layout planning and eligibility for concrete instances used only by non-generic code (construction,
   matching, results, locals, fields, arrays), with `Result<Int, E>`, `Result<String, E>` and `Result<Void, E>` as the
   first fixtures.
2. Specialized generic functions and enum methods over an instance (`map`, `mapErr`, `andThen`, `unwrapOr`), and `try`.
3. Widening through the existing E3, E6 and E7 work (class and virtual value calls, Dynamic and reflection adapters,
   closure descriptors), measured by the standard library's own `Result` users: `Json.parse`, `std.fs`, `std.net`, wire
   decoding and RPC.

## Acceptance

- The measurements above give 0 bytes per call for `Ok`, `Err` and `try` on HashLink, Wasm32 and Wasm GC, inlining on and
  off, at 8 and 1,024 calls, with collector roots exercised under stress collection on Wasm32.
- Cold, warm and edited builds agree, with reuse checking; an edit that changes an instance between inline and boxed
  reloads the domain, as a non-generic enum's representation change does.
- No regression in self-compile, the incremental benchmarks or live server data, and a measured decrease where standard
  library `Result` users run per call.

## Consequences

- Returning a `Result` costs what returning its payload costs, so fallible APIs need no allocation-free variant beside
  them, and `try` is free to use in hot code.
- The same work makes other small generic enums inline (`Option`-like types, generic tokens and events) under the same
  rules.
- Code size grows with the number of concrete instances that are specialized; shared helpers for identical layouts bound
  it, and the perf guard measures it.
- A `Result` crossing `Dynamic` or reflection still allocates its box there, as any inline enum does. Converting one to a
  String is no such crossing: an enum whose enum is known prints through a helper of its type (`EnumTextGenerator`), with
  the text the runtime gives it, so interpolating an error, or `unwrap`, which does, keeps the enum inline.

## Considered

- **Typed throws** (decision 1): the cost is in the representation, and the language already has the call-site marking
  typed throws would bring.
- **An opt-in value enum declaration** (`struct enum`): it would make the cost visible at the declaration, but it splits
  enums into two kinds whose meaning is the same, contradicts the existing rule that allocation strategy is not
  observable, and leaves every existing generic enum boxed until someone annotates it.
- **Making `Result` a compiler built-in** with a fixed two-lane layout: quicker for one type, but a second enum
  representation path beside the general one, and no help to other generic enums.
- **Relying on inlining and scalar replacement**: an inlined callee switched on at once still allocates today, and a
  call that is not inlined never would; the value must travel by value across calls.
