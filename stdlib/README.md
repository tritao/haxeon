# Realtime Haxe standard library

This directory contains the source-level standard library compiled by
realtime-haxe. Sources under `haxe/` are selectively adapted from the Haxe
4.3.7 standard library rather than copied wholesale: the compiler currently
uses a deliberately smaller language and runtime ABI than the official Haxe
HashLink target.

The pinned upstream version and every imported file are recorded in
`UPSTREAM.md`. Imported sources retain their upstream copyright and MIT
license notices. Keep local compatibility edits small and document them next
to the source entry.

Declarations under `hl/` are target ABI façades owned by this project. They
carry explicit representation metadata and are not copies of upstream stdlib
implementations.

The portable part of the standard library, which the compiler's own stock Haxe build compiles as well, lives in
`lib/portable` and is registered beside this directory: `portable.io`, and `portable.toml` (TOML 1.0 documents, read into the values
`haxe.Json.parse` gives and written back).

Register this directory with `Compiler.addSourceRoot("stdlib")`. Modules are
then discovered from their imports and type references, loaded only when they
enter the reachable dependency graph, and retained in the compiler's module
cache. Explicitly supplied modules take precedence over files in source roots.

Do not put compiler implementation sources from HaxeFoundation/haxe here. The
compiler and the standard library have different licenses.

## Tests

`std.test` is the standard library's test support: `@:test` functions in a package's tests project, which `haxeon test`
finds and runs, and `Expect` for what they check ([TESTS.md](../docs/reference/TESTS.md)).

Optional `SourceLocation` parameters (the prelude's `std.SourceLocation`; Haxe's
`haxe.PosInfos` is another name for it) are populated by the compiler with the
call-site file, one-based line, enclosing class, and method. These values are
embedded in generated code and refreshed when an incremental edit moves the
call site.

The source exception subset provides the prelude's `Exception` and `ValueException` (Haxe's
`haxe.Exception` and `haxe.ValueException` are typedefs of them), and `haxe.CallStack`. Exception objects retain messages, wrapped values, and
previous-exception chains. As on Haxe's HashLink target, `throw` throws a value
as it is: `catch (e:Exception)` wraps a value that is no exception in a
`ValueException`, a catch of another type tests the value a
`ValueException` wraps, and `catch (e:Dynamic)` binds the thrown value. Stacks resolve through HashLink's native stack
capture: `CallStack.exceptionStack()` the frames of the last throw, `CallStack.callStack()` and a new exception's `stack`
the frames calling them. `CallStack.toString` and `Exception.details()` print them as Haxe does on HashLink
(`Exception: <message>`, then `Called from Class.method (file line N)` per frame, a `previous` chain joined by
`Next`). Frame names are Haxeon's: a static method is `Class.method` (Haxe's `$Class.method`), a lambda keeps its
`$lambda:` name, and a function the inliner spliced into its caller has no frame of its own. On Wasm stacks are empty.

`EReg` accepts both `new EReg(pattern, options)` and Haxe regex-literal syntax.
The current deterministic subset treats patterns literally and supports `i`
and `g`, match inspection, replacement, and splitting. Character classes,
captures, anchors, and other advanced operators remain future work.

Core `List<T>` values use the Array runtime representation. The compatibility
surface includes construction with inferred or explicit element types, `add`,
`iterator`, direct iteration, and `length`.

Compiling the upstream `utest` library (`vendor/utest`), as ported code would, is tracked in
[Upstream utest compatibility](../docs/internals/UTEST_UPSTREAM_COMPATIBILITY.md).
