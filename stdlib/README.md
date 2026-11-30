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
`lib/haxeon-io` and is registered beside this directory: `haxeon.io`, and `toml` (TOML 1.0 documents, read into the values
`haxe.Json.parse` gives and written back).

Register this directory with `Compiler.addSourceRoot("stdlib")`. Modules are
then discovered from their imports and type references, loaded only when they
enter the reachable dependency graph, and retained in the compiler's module
cache. Explicitly supplied modules take precedence over files in source roots.

Do not put compiler implementation sources from HaxeFoundation/haxe here. The
compiler and the standard library have different licenses.

## utest compatibility

The `utest` package provides a synchronous subset of the upstream API:
`utest.Test`, `utest.Assert`, `utest.Runner`, and `utest.ui.Report`. Assertions
include `equals`, `notEquals`, `isTrue`, `isFalse`, `isNull`, `notNull`, and
`fail`, plus `floatEquals`, `contains`, `notContains`, and untyped `raises`.

The synchronous runner supports `setupClass` and `teardownClass` around each
case, plus `setup` and `teardown` around every test. Teardown hooks still run
after setup or assertion failures, and hook failures have separate counters.
`Runner.addCase(test, filter)` and `Runner.globalPattern` provide substring
filtering without requiring `EReg`. Synchronous events are available through
`onStart`, `onProgress`, and `onComplete`; listeners use the familiar
`dispatcher.add(callback)` form.

Haxeon does not yet execute build macros. Instead, `utest.Test` uses
`@:discoverMethods("test", "spec")` to generate registration for parameterless
instance methods with those prefixes. Explicit `registerTests()` overrides the
generated registration. Async tests, positional assertion metadata, regular
expression patterns, and alternate report formats are not yet supported.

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

The pinned upstream source and module-by-module analysis baseline are documented
in [Upstream utest compatibility](../docs/internals/UTEST_UPSTREAM_COMPATIBILITY.md).
