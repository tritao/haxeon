# Haxeon standard library

This directory contains Haxeon's source-level standard library, organized into
three top-level source directories:

- `std/` — Haxeon's standard library modules (`std.*`), including prelude
  declarations (`Any`, `Math`, `Result`, `Exception`, etc.) that are available
  unqualified in every module.
- `runtime/` — target ABI façades and compiler-lowered runtime helpers (such as
  `runtime.NativeHandle` and `runtime.RawBytes`). They carry explicit
  representation metadata and are owned by this project.
- `compat/` — legacy Haxe 4 compatibility modules (`haxe.*`, `sys.*`, `hl.*`,
  and top-level Haxe 4 classes) gated behind `--compat=haxe` and selectively
  adapted from the Haxe 4.3.7 standard library.

The pinned upstream version and every imported file are recorded in
`UPSTREAM.md`. Imported sources retain their upstream copyright and MIT
license notices. Keep local compatibility edits small and document them next
to the source entry.

The portable part of the standard library, which the compiler's own stock Haxe build compiles as well, lives in
`lib/portable` and is registered beside this directory: `portable.io`, and `portable.toml` (TOML 1.0 documents, read into the values
`haxe.Json.parse` gives and written back).

When embedding the compiler, pass this directory to its constructor
(`new Compiler("stdlib")` from the checkout root). It registers the standard
and portable libraries; use `addSourceRoot` for application sources. Modules are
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

`EReg` and `~/pattern/options` use [`std.regex.Regex`](../docs/reference/TEXT.md#regular-expressions).
The engine supports character classes, captures and anchors, but rejects backreferences and
lookaround. For a pattern supplied at runtime, `Regex.compile(pattern)` returns a
`Result<Regex, RegexError>` instead of throwing as `new EReg(pattern, options)` does.

Core `List<T>` values use the Array runtime representation. The compatibility
surface includes construction with inferred or explicit element types, `add`,
`iterator`, direct iteration, and `length`.
