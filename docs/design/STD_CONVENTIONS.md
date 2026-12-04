# Standard library conventions

Status: proposed. It collects the rules that [ADR 0007](../adr/0007-standard-library-layout.md) and
[ERROR_MODEL.md](ERROR_MODEL.md) decided for `std`, and adds the ones std follows only by habit, so a new API can be
checked against one list. The rules hold for `stdlib/std` and `stdlib/runtime`; packages in `packages/` follow them for
their public API. Haxe's API keeps its own shape in the compatibility package (ADR 0007, section 9) and is not bound by
them.

## Where a declaration lives

- **One prefix, packages by domain** (ADR 0007, sections 1 and 4): `std.fs`, `std.json`, `std.net`, never by target or by
  implementation. A module that a target cannot serve is absent there, with an `#error` or `@:only` that says why
  ([ADR 0021](../adr/0021-target-only-declarations.md)); no module is half-present, with functions that throw "not
  available on this target".
- **std and the runtime never use the compatibility package:** no `Std`, `Sys`, `Math`, `StringTools`, `Lambda`,
  `DateTools`, `Reflect`, `StringBuf`, `EReg`, `haxe.*` or `sys.*`. The compatibility package is built on std, never the
  other way.
- **The runtime is not a program's API** (ADR 0007, section 5). What a program needs from it gets a public std home
  (`std.memory.Collector`).
- **A class only when it has instances.** A group of operations with no receiver is a module of functions, called as
  `Module.function(...)` after `import std.package.Module;` (`Json.parse`, `Base64.encode`, `Sha256.digest`). A class of
  static functions only is Haxe's habit; the call reads the same, but the module form needs no class and has no
  constructor to hide.
- **Operations of a type are its methods** (ADR 0007, sections 7, 21, 22 and 24): `text.startsWith(prefix)`,
  `values.any(f)`, `x.floor().toInt()`, not a helper class. A built-in type's methods are `std.builtin` functions the
  compiler maps; programs call the methods, never those modules.

## Names

- **Full words; an acronym is a word:** `Json`, `Url`, `Dns`, `IpAddress`, `Sha256`, `isAbsolute`, never `JSON` or
  `abs` for absolute.
- **No `get` prefix.** A value a type holds is a noun (`length`, `name`, `path`); an action is a verb (`read`, `connect`,
  `digest`).
- **A `Bool` query starts with `is` or `has`** (`isEmpty`, `isClosed`, `hasNext`); a pair says what each answers
  (`any`/`all`, not `exists`/`foreach`).
- **Construction and conversion:**
  - `new Type(...)` makes an instance from its fields;
  - `Type.of(...)` builds one from parts, checking them (`JsonObject.of(fields)`);
  - `Type.fromX(x)` and `value.toX()` convert between representations (`Random.fromEntropy()`, `bytes.toHex()`,
    `value.toInt()`);
  - `parse` reads text and answers a `Result` (`Numbers.parseInt`, `Json.parse`); a lenient prefix reader is Haxe's,
    not std's.
- **An iterator a method answers is a class of its own,** not a structure of closures (ADR 0007, section 22).

## Values

- **Absence is `T?`** (ADR 0007, section 3), the one way to say a value may be missing; std has no `Option`. Until the
  `T?` syntax exists, signatures write `Null<T>`.
- **A span of time is `Float` seconds;** a wall-clock time is seconds since the Unix epoch; a monotonic point is an
  `Instant` (ADR 0007, section 12).
- **Counts and sizes that can pass 2^31 are `Int64`** (ADR 0007, section 5), the language's primitive, not
  `haxe.Int64`.
- **Text conversion is interpolation** (`'$value'`), which calls a type's `toString()`; a type test is `is`
  (ADR 0007, section 25). Text is built with `std.text.StringBuilder` and laid out with `Format`.
- **Constants without a receiver** live in a module of their own (`std.math.Constants`), since a built-in type takes no
  statics.

## Failures

These restate [ERROR_MODEL.md](ERROR_MODEL.md) for an API's author.

- **An expected failure returns `Result<T, E>`.** `E` is the module's error enum, named for its domain (`FileError`,
  `NetError`, `JsonError`, `WireError`), whose cases name each failure and carry its data (`NotFound(path)`,
  `Invalid(at)`). No function answers a failure with `Bool`, `null`, a sentinel or a thrown string.
- **A misuse throws `Exception`:** a broken precondition (a negative capacity, an index outside the bytes), a call on a
  closed handle. The message says what is wrong, readable on its own (`"a buffer's capacity must be positive"`, `"the TCP
  stream is closed"`), and names no location: the exception's stack does, on every target that reports one (HashLink;
  Wasm with `--wasm-host-stacks`, which `haxeon test` and development builds of web apps give). A hand-written
  `Type.member:` prefix repeats the stack and goes stale when the code moves.
- **Throwing inside a module to unwind is allowed** when the module turns it into its `Result` before returning (the wire
  readers throw `WireFailure` and settle it at each entry point). No such exception crosses a public function.
- **A misuse is not part of the signature;** a documented `@throws` names only what a caller could avoid.

## Documentation

- **Every public declaration is documented** (E1032). A doc comment says what the call answers or does, its units, and
  its failures; not how it is implemented, and no dates or measurements.
- **A module of functions opens with a comment** saying what it holds and how it is called (`called as Json.parse(text)
  after import std.json.Json;`), and pointing to its neighbours when there is a choice (`JsonReader` for a token at a
  time).

## How the rules are kept

| Rule | Check |
|---|---|
| Public declarations documented | E1032 in the typer |
| Lambdas as arrows, imports in order, unused imports | `haxeon lint`, run by the pre-push hook |
| No compatibility-package names in std and the runtime | to add: a lint rule over `stdlib/std` and `stdlib/runtime` |
| The compiler names only std and runtime declarations | to add: a compiler test over `StdlibNames` (ADR 0007 phase B) |
| No class of static functions only | to add: a lint rule over `stdlib/std` |
| Misuse messages name no location | to add: a lint rule over `stdlib/std` |
| `T?`, not `Null<T>`, in public signatures | to add with the `T?` syntax |

A rule without a check drifts: new runtime code called `Std.string` the same day std stopped using it.

## Where std does not follow them yet

- **Classes of static functions:** `Comparison`, `std.io.Ranges`, `std.net.Dns`, `std.process.Environment`,
  `std.text.unicode.Graphemes`, `std.text.unicode.CaseMapping`, `std.wire.JsonWire`, `std.wire.MessagePack`,
  `std.wire.MessagePackFrame`, `std.test.Expect`, `std.test.TestCommand`, and the `std.builtin` method modules, whose
  compiler table names their classes. Each becomes a module of functions; the calls do not change.
- **`haxe.Int64`** in std's signatures and bodies (`JsonValue.Integer`, the wire readers and writers, `FloatBits`), until
  the `Int64` primitive ([ADR 0019](../adr/0019-int64-primitive.md)) replaces it.
- **`Null<T>`** in public signatures, until `T?` exists.
- **`get` names:** `BytesBuffer.getBytes()`, `MessagePackWriter.getBytes()` and `JsonWireWriter.getString()` answer
  what was written, and become `toBytes()` and `toString()`; `bytes.getString(position, length)` keeps Haxe's name
  since `haxe.io.Bytes` is a typedef of `std.bytes.Bytes`, and is renamed when the compatibility package adapts `Bytes`
  instead of aliasing it.
