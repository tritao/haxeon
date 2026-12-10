# 33. A failed runtime check throws a `RuntimeError`

Date: 2026-12-08

## Status

Accepted 2026-12-08: one class with a kind, every `hl_error` through the hook, parsers in scope. Follows the error model
([ERROR_MODEL.md](../design/ERROR_MODEL.md)): Haxeon's own code throws only `Exception` and its subclasses. The runtime
does not yet.

## Context

When a runtime check fails (an index outside an array, a read through null, a cast that does not hold), each target
throws something different:

- **HashLink** (and HL/C and the AOT backend, which share `native/runtime`): `hl_error` throws a `Dynamic` holding raw
  UCS-2 bytes, such as "Array index out of bounds". That value is not a Haxeon `String`, so `catch (e:String)` does not
  catch it and `catch (e:Exception)` wraps it in a `ValueException`. The JIT's null checks add the field name
  (`Null access .value`).
- **Wasm** (wasm32 and Wasm GC, since `0bce462c2`): the same message, as a Haxeon `String`. Before that, both threw
  null, which code that keeps a failure to rethrow later (`if (failure != null) throw failure`) read as no failure. The
  web UI host's out-of-range font write stayed hidden that way.

So the same program catches a failed check on one target and misses it on another. And what it catches is text: code
that wants to treat a bad index differently from a null read has to compare messages.

## Decision

1. **A failed runtime check throws `std.RuntimeError`**, a subclass of `Exception` in the prelude:

   ```haxe
   class RuntimeError extends Exception {
   	public final kind:RuntimeErrorKind;
   }

   enum RuntimeErrorKind {
   	IndexOutOfBounds; // an index outside an array, a byte outside Bytes
   	NullAccess; // a read, write or call through null
   	InvalidCast; // a cast or a Dynamic conversion that does not hold
   	InvalidLength; // a negative length, or one too large to allocate
   	InvalidState; // the runtime's own structures are not what the code built (a bug in the runtime or in unsafe code)
   }
   ```

   `message` keeps today's text ("Array index out of bounds", "Null access .value" where the field is known), so a
   report reads as before. `kind` is what code branches on. It is one class with an enum, not a subclass per kind, so a
   new kind is one enum case and the runtime makes every failure the same way.

2. **Every target makes it through one Haxe function**, `RuntimeError.raise(kind, message)`, which throws. `kind` is the
   kind's index, so C and Wasm call it without building an enum value; `message` is the runtime's own text, or null for
   the kind's default. No backend writes message text any more.
   - **Wasm:** a failed check calls `raise` with the kind's index, in place of today's message strings
     (`WasmRuntimeFailure`, wasm32's static-data messages and Wasm GC's message functions all go). A module without
     exceptions still traps.
   - **HashLink, HL/C and AOT:** the program registers `raise` with the runtime when it starts. `native/runtime` reports
     a failed check through `haxeon_runtime_fail(kind, detail)`, which calls it. In the fork, `hl_error` and
     `hl_null_access` call it as well once it is registered. That is one hook in `std/error.c`, not a change at each of
     the 80 call sites. A failure before registration, or from an `hl_error` that names no kind, is `InvalidState`
     with the VM's message. The registration (`RuntimeError.install`) is the same source on every target; the Wasm
     runtimes take nothing from it.
   - A program carries `RuntimeError` when it has a `catch`. Without one, a failed check ends the program either way.

3. **What a catch sees.** `catch (e:RuntimeError)` and `catch (e:Exception)` catch it on every target, without wrapping.
   `catch (e:Dynamic)` binds the `RuntimeError`, and `'$e'` is its message. `catch (e:String)` no longer catches a
   failed check. It never did on HashLink, and has on Wasm only since `0bce462c2`. An uncaught failure prints as an
   uncaught `Exception` does, with its stack.

4. **Parsing is not a check.** `Int64.parseString` and other parsers report bad input as an expected failure, by the
   error model: the `Result` form is the type's own `parse` ([ADR 0007](0007-standard-library-layout.md) section 26),
   and Haxe's throwing form throws `Exception` with the parse error through it. They do not throw `RuntimeError`.

## Consequences

- One failure type on every target. Tests can match `kind`, not text, and the HashLink-only `catch (e:Dynamic)`
  workaround in `runtime-errors` goes.
- A program that catches anything now includes `RuntimeError`, its kind enum and `raise`. On Wasm this replaces the
  per-message data, so most modules should not grow. The benchmarks will show it.
- The fork gains one hook, in `std/error.c`.
- Code ported from Haxe that caught a runtime failure as a `String` (possible only on Wasm, and only since `0bce462c2`)
  must catch `RuntimeError` or `Exception`.

## Steps

1. `std.RuntimeError`, `RuntimeErrorKind` and `raise`; the parity test matches `kind` on every target, failing first.
2. Wasm: failure sites call `raise`; delete `WasmRuntimeFailure` and the message data.
3. HashLink family: `haxeon_runtime_fail` in `native/runtime`, the fork hook, registration at program start.
4. Parsers, after ADR 0007 section 26: `Int64.parseString` throws `Exception` through `Int64.parse`, and the native
   parsers go (the HashLink one once `bootstrap/compiler.hl` no longer calls it).
