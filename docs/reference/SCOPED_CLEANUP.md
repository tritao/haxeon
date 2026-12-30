# Scoped cleanup

Scoped cleanup runs cleanup code when a scope exits.

## Syntax and registration

```haxe
import std.fs.FileHandle;

function read(path:String):Result<String, String> {
    scoped var file = try FileHandle.open(path, Read).mapErr(error -> error.describe());
    defer println('Finished reading $path');
    return file.readText().mapErr(error -> error.describe());
}
```

`defer` is a statement followed by a statement or block. `scoped var` is a local binding with a required initializer,
optionally with an explicit type (`scoped var file:Null<FileHandle> = open()`). It uses `scoped`, not `using`, which already
means static extensions in Haxe. A scoped declaration introduces one binding; it is not a field, parameter, or loop
header. Its scope and visibility are those of an ordinary local. A defer belongs to its immediately enclosing lexical
block; require braces where no block exists. It is registered only when execution reaches it. A scoped binding registers
its disposal only after its initializer completes successfully. A null initializer registers a no-op cleanup. An
exception from initialization therefore cannot dispose an uninitialized value, but earlier registrations still run.

Each block invocation has its own registrations. On every exit, registered actions run exactly once in reverse order,
interleaving `defer` and scoped declarations. This includes fallthrough, return, break, continue and an exception.
Nested blocks unwind from inner to outer. A loop body block is entered and cleaned up on each iteration, including
`continue` and `break`; a registration outside the loop belongs to its surrounding block. Return values and other
exit operands are evaluated once before cleanup. Deferred statements execute at exit, observing the then-current values
of ordinary locals, rather than snapshots at registration. They may declare their own locals and nested cleanups.

A deferred statement must be valid where declared and type-check as a statement. Its control flow cannot return from
the enclosing function or break/continue to a target outside the deferred statement; internal loops and function
returns in nested functions retain their usual meanings. This avoids replacing an already pending exit with a second
nonlocal transfer. Deferred code can throw. Closures created inside it have ordinary closure semantics; the compiler
must not introduce a closure merely to implement cleanup.

## Failures

Every registered cleanup is attempted even if a later cleanup throws. The first exception in exit order is primary:
if the body is already throwing, it remains primary; otherwise the first cleanup exception becomes primary and cancels
a pending normal transfer. Later cleanup exceptions are suppressed, without replacing the primary exception. They do
not require allocating an aggregate or attaching a list; the original exception identity and stack are retained. After
all cleanups run, the primary exception propagates to the enclosing handler. This deterministic rule prevents a failed
release from hiding the cause of unwinding and works with arbitrary thrown values. Traps, process termination and
unrecoverable runtime failures are outside language exception handling and do not promise cleanup.

## Disposable and scoped values

The standard library declares `interface Disposable { function dispose():Void; }`. Classes, structs and enums opt in
with `implements Disposable` and satisfy the ordinary interface conformance rules; method shape alone is insufficient.
A scoped initializer's static type must conform, or be `Null<T>` where `T` conforms. Generic parameters require a
`Disposable` bound. Disposal dispatches according to the statically known conformance, without forcing a struct into
an interface box. For `Null<T>`, test presence and call `dispose()` only on a present value. The binding is immutable:
assignment, compound assignment, increment and other rebinding are errors. Mutating a value through its permitted
methods or fields follows ordinary type and place rules; disposal acts on the bound value, not a second copy.

Scoped bindings are a local lifetime aid, not an ownership proof. Reject direct local escapes of the scoped value:
returning it, assigning it to a field, static, array or map element, or non-scoped local, capturing it in a closure, and
converting it to `Dynamic`. Calling methods on the binding and passing it as an argument to functions or methods on
other objects are allowed. A callee retaining or returning the argument is not detected, as with C# `using`; neither are
hidden aliases from before the initializer, native code, or arbitrary unsafe operations. These rules do not establish
unique ownership. Diagnostics should name the scoped binding and the escaping operation. A future checked borrowing
contract could tighten argument passing without changing cleanup semantics.

Direct and constrained generic calls on an enum conformance use statically generated methods. Converting an enum to an
interface-typed value creates an adapter at that ordinary interface boundary. This conversion is separate from scoped
cleanup and from inline enum layout.

## Target guarantees

Cleanup actions are emitted directly as structured control flow in the enclosing function, not as closures or
heap-allocated stacks. Regardless of target or whether inlining is enabled, scoped cleanup carries these guarantees:

- **No hidden allocation.** Neither `defer` nor `scoped var` creates a closure, per-scope object, interface box for a
  concrete struct, or heap-allocated cleanup stack.
- **Exact order and identity.** Host JIT, host release AOT, Wasm32, and Wasm GC all run registered cleanups in reverse
  order and preserve the primary exception's identity and stack trace.
- **HashLink stack preservation.** When an exception unwinds a scope on HashLink (JIT or AOT), its native stack trace is
  saved on the scope's own stack frame and restored before rethrowing, so a nested throw inside a cleanup cannot
  overwrite the primary trace. Ordinary `try`/`catch` handlers do not reserve this storage.
- **Wasm lowering.** Wasm32 and Wasm GC use their standard exception and control-flow instructions with typed locals
  for exit state and nullable values.

Source positions are preserved inside cleanup blocks for debugging, and cleanup ordering behaves identically with
inlining on or off.

## Functions, iterators and scope

A function call has its own lexical scopes. Referencing an ordinary local inside a `defer` body does not extend its
lifetime past the enclosing block, because the deferred code runs before that block exits. A closure cannot capture a
`scoped var` binding, even when invoked immediately or passed to a borrowed callback parameter.

Iterator objects are ordinary objects and do not keep a lexical block active; cleanup runs when the block exits.
Scoped cleanup is a synchronous lexical mechanism: it does not model suspended frames, generator cancellation,
finalizers, move-only ownership, or general borrow checking.
