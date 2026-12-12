# 7. The standard library's layout

Date: 2026-11-27

## Status

Proposed. Breaks compatibility with Haxe's standard library on purpose; Haxe's API moves to a package of its own.

## Context

The standard library (`stdlib/`) grew from a vendored subset of Haxe's, and its layout is that history:

| Prefix | Modules | What is there |
|---|---:|---|
| root package | 21 | `Std`, `Sys`, `Math`, `StringTools`, `Lambda`, `DateTools`, `Reflect`, `Date`, `EReg`, `List`, `Xml`, `StringBuf`, and Haxeon's `Result`, `MustUse`, `Flags`, `Equatable`, `Hashable`, `Diffable`, `Disposable`, `Observable`, `Any` |
| `haxe.*` | 38 | bytes and streams (`haxe.io`), `Json`, `Int64`, `Exception`, `ds.Option`, `crypto`, `xml`, `Timer`, `PosInfos` |
| `sys.*` | 17 | `FileSystem`, `io.File`, `io.Process`, `net.Socket`, `thread.*` |
| `haxeon.*` | 67 | `async`, `reactive`, `rpc`, `wire`, `collections.HashMap`, profiling, `wasm` host bindings |
| `runtime.*`, `hl.*` | 17 | the implementation: `MemoryFileSystem`, `FloatText`, `NativeSpan`, `hl.Gc` |
| `utest.*` | 7 | a test framework ported from Haxe's ecosystem |

What that costs:

- **No place says where a thing is.** Bytes are `haxe.io`, files are `sys`, a hash map is `haxeon.collections`, an
  `Option` is `haxe.ds` and a `Result` is the root package. A reader has to know the history to find an API.
- **`sys` groups by Haxe's targets, not Haxeon's.** Haxe has `sys` for the targets with an operating system, against
  JavaScript and Flash. Haxeon's targets are HashLink, C, Wasm32 and Wasm GC; what one lacks is not "a system" but
  particular things (processes and sockets on Wasm), and `sys` cannot say which.
- **More than one way to do a thing.** `Sys` had its own path operations beside `sys.FileSystem` until `503c7d3ef`; files
  are reached through `sys.FileSystem`, `haxeon.filesystem` (NativeKit's) and, on Wasm, `runtime.MemoryFileSystem`.
- **Three error styles.** Haxe's API throws strings, NativeKit's throws `NativeKitError`, and some calls answered with a
  `Bool` or `null`; [ERROR_MODEL.md](../design/ERROR_MODEL.md) now says expected failures return `Result`.
- **Helpers instead of methods.** `Std.parseInt`, `StringTools.startsWith`, `Lambda.map` and `DateTools` exist because
  Haxe types could not have methods added; Haxeon's enums and types can.
- **The root package is crowded.** `Result` reserves its name for every program, and an HXI projection without a package
  already ran into it.
- **The brand is in the names.** `haxeon.*` puts the product's name in every import, against the rule that only
  product-facing names carry it.

## Decision

### 1. One prefix: `std`

Every standard-library module is under `std`. The compiler reserves the prefix: a source outside the standard library
may not declare `package std...`. `std` names what it is, does not depend on the product's name, and cannot collide with
a user's or a registry package, as a bare `io` or `fs` would.

### 2. The prelude is what the compiler knows by name

A program uses the prelude without an import. It holds exactly the declarations the compiler names, and nothing else:

| Names | Why the compiler knows them |
|---|---|
| `Int`, `Float`, `Bool`, `String`, `Array`, `Map`, `Void`, `Dynamic`, `Any` | the core types |
| `Result` | `try` propagation and must-use |
| `Class`, `Enum`, `TypeValue` | a type named where a value goes is one, and a type test takes one ([TYPE_VALUES.md](../design/TYPE_VALUES.md)) |
| `EnumValue` | every enum satisfies it as a bound without declaring it, which `haxe.EnumValueTools` is written over |
| `MustUse` | must-use (`E1033`) |
| `Equatable`, `Hashable`, `Comparable` | structural `==`, map keys and `std.Comparison.compare` check them |
| `Diffable`, `Observable`, `Flags` | the compiler generates their implementations |
| `Disposable` | a scoped binding requires it, and disposes of it at the end of its scope |
| `Exception`, `ValueException` | the base of what code throws, and what a catch of it sees of a thrown value that is no exception ([ERROR_MODEL.md](../design/ERROR_MODEL.md)) |
| `SourceLocation` | the compiler fills an optional argument of the type with where the call was written; Haxe's `haxe.PosInfos` is its compatibility name |
| `Display`, `Debug`, `Formatter` | interpolation, concatenation and `trace` resolve to them ([TEXT_FORMATTING.md](../design/TEXT_FORMATTING.md)) |
| `trace` | the compiler fills its position |
| `print`, `println` | the compiler binds them to the runtime's standard output, as it binds `trace`, and converts their value as interpolation does; nearly every program prints, and `std.io.Stdio.stdout()` is for code that handles a failed write |

A declaration the compiler does not name is imported from its package, however often it is used: the rule decides, not
taste. A name the compiler comes to know joins the prelude in the same change.

The prelude is an implicit import, not declarations in the root package: its declarations live in `std` packages
(`std.Result` and so on), and a program's own names shadow them, whether declared in its modules or imported. A program
may declare its own `Result` or `Flags`, as an HXI projection without a package now cannot, and a name joining the prelude
breaks no program.

### 3. Absence is `T?`, not `Option`

A value that may be absent is `T?` (today's `Null<T>`), the one way to say so; `std` has no `Option`, and
`haxe.ds.Option` goes to the compatibility package (section 9). Nothing in the compiler, the packages or `lib/`
uses `Option` today.

- **It narrows.** After `x != null`, `x` is a `T`; `?.` and `??` read it without a `switch` or an `unwrap`.
- **It costs nothing.** `T?` takes the inline presence layout (a flag beside the value, as `Null<S>` of a struct has
  now); `Option` is a boxed generic enum, and inline generic enums (STRUCTS.md E8) would only bring it level.
- **It is the C ABI's and Haxe's.** A `T?` reference is a nullable pointer, and ported code already says `Null<T>`.
- **Nesting is the API's job.** `T??` is `T?`, so a lookup of a map whose values are optional cannot answer "no key"
  apart from "a key whose value is absent" in its return type. Such an API says it another way: `exists(key)`, an entry
  or a cursor, or a `Result` when a missing key is a failure.

This is only sound once the language has two things it does not have yet, and they are prerequisites of this section,
not part of it ([FUTURE_LANGUAGE.md](../design/FUTURE_LANGUAGE.md), change 1):

- **Non-null by default.** A plain `T` is never null, so `T?` is what says a value may be absent. Today any reference
  may be null, and `Null<T>` of a reference tells the compiler nothing.
- **No silent default.** A `T?` reads as a `T` only once narrowed. Today a null `Null<Int>` reads as `0` wherever an `Int`
  is expected, which is why `Result` has no accessor returning `Null<T>` ([ERROR_MODEL.md](../design/ERROR_MODEL.md)).

Until they land, `std` APIs return `Null<T>` where a value may be absent and document it, so the move to `T?` is a
rename.

### 4. Packages by domain, not by target

| Package | Contents | From |
|---|---|---|
| `std.reflect` | reflection, dynamic field access, `Type` | `Reflect`, `haxe` |
| `std.collections` | `HashMap`, `List`, `ReadOnlyArray`, sorting | `haxeon.collections`, `haxe.ds`, root |
| `std.text` | `StringBuf`, regular expressions, character codes, number formatting | root, `haxe` |
| `std.bytes` | `Bytes`, `BytesBuffer`, hex, encodings | `haxe.io` |
| `std.io` | `Reader`, `Writer`, `IoError`, `BufferedReader`, `BufferedWriter`, the standard streams (`Stdio`) | `haxe.io`, `Sys` |
| `std.math` | functions of `Math` with no receiver; the number types are built-in (section 26) | root |
| `std.time` | `Date`, `Timer`, monotonic and CPU time | root, `haxe`, `Sys` |
| `std.json`, `std.xml` | parsing and printing | `haxe` |
| `std.crypto` | `Sha256`, `Base64` | `haxe.crypto` |
| `std.fs` | files and directories, section 8 | `sys`, `haxeon.filesystem`, `runtime.MemoryFileSystem` |
| `std.process` | the process's arguments and environment, child processes | `Sys`, `sys.io` |
| `std.net` | sockets, hosts | `sys.net` |
| `std.thread` | threads, locks, conditions, thread-local values | `sys.thread`, `haxeon.Threads` |
| `std.async` | `Future`, `Promise`, `Outcome` | `haxeon.async` |
| `std.reactive` | signals, derived values, effects | `haxeon.reactive` |
| `std.wire`, `std.rpc` | wire formats, RPC | `haxeon.wire`, `haxeon.rpc` |
| `std.profile` | profiling spans and counters | `haxeon.Profile*` |
| `std.memory` | the collector: what it allocated, its census and its controls; scratch arenas | `hl.Gc` |
| `std.wasm` | what a Wasm guest exchanges with its host | `haxeon.wasm` |

What a target lacks, it lacks by module: importing `std.process` for Wasm is a diagnostic that names the target, as an
unsupported feature is today. No module is half-present, with functions that throw "not available on this target".

### 5. The implementation is not a prefix

`runtime.*` and `hl.*` stop being packages a program can import. Their declarations become `internal` to the modules
that use them, or move to one internal package the compiler keeps out of a program's imports. What a program legitimately
needs from them (`hl.Gc`'s counters and controls, for one) gets a public home: `std.memory.Collector`.
Its names say what a call does, not how HashLink does it (`collectFully`, not `major`); its counts and sizes are
`Int64` and its times seconds, as std's are elsewhere. `hl.Gc` keeps HashLink's own natives, doubles and microseconds,
for the code stock Haxe compiles: the compiler and the VM's tests. A target declares what its collector can do: wasm32's
collects and counts its collections, so `Collector` has those three members there, and the rest are `@:only(hl)`
([ADR 0021](0021-target-only-declarations.md)); Wasm GC leaves collection to the engine, so `Collector` is a compile
error there, as `hl.Gc` is on every Wasm target.

### 6. Errors follow ERROR_MODEL.md everywhere

An expected failure returns `Result<T, E>` with an error enum of the module (`FileError`, `ProcessError`, `NetError`);
a misuse throws an `Exception`. No function answers a failure with `Bool`, `null` or a thrown string.

`Exception` is the prelude's, not `haxe.Exception`: the standard library must not depend on the compatibility package
(section 9), where `haxe.Exception` becomes a typedef of it. It holds a `message`, the exception it was thrown for
(`previous`) and the stack where it was thrown. The standard library throws `Exception` itself for a misuse, with no
family of subclasses: a misuse is a bug in the caller, which a family of types would invite catching and carrying on
from. A package adds a subclass where its callers tell failures apart (`CompileError`, `GpuException`); until then, it
is the message that differs. It is the prelude's `std.Exception`, as `Result` is `std.Result`.

### 7. Methods instead of helper classes

`Std`, `StringTools`, `Lambda`, `DateTools` and most of `Math` become methods of the types they serve:
`s.startsWith(prefix)`, `Int.parse(s)` returning a `Result`, `values.map(f)`, `x.abs()`. Free functions remain where
there is no receiver (`std.math.max(a, b)`).

### 8. `std.fs`

The first package built to this layout, because files are where the three APIs and error styles meet. Its natives are the
runtime's own ([ADR 0008](0008-native-layers.md)):

- **Paths as the operating system reads them.** `Files.read(path)`, `Files.remove(path)` and the rest take a path and
  resolve it as the system does: absolute or against the working directory, `..` and symbolic links followed. That is
  what the compiler, a build script and a tool need, and they are most callers.
- **Confinement is opt-in.** `Root.open(path)` is a directory that nothing reached through it can leave: `..` and
  symbolic links resolve only beneath it, or fail with `EscapesRoot`. It has the same operations, as methods
  (`root.read(path)`), for code that serves files to someone it does not trust (a workspace server, a plugin host, a
  sandboxed app). Confining every operation instead would make ordinary code open directories first, and fail where a
  kernel lacks safe resolution; such a kernel fails only a `Root` (`Unsupported`). The Wasm in-memory filesystem
  implements both, and a WASI target maps a `Root` to a preopened directory.
- **A path type.** `Path` is an abstract over `String` that stays normalized and joins with `/`; no path is built by
  concatenation.
- **Typed failures.** Each operation returns `Result<T, FileError>`: `NotFound`, `AlreadyExists`, `NotEmpty`,
  `NotADirectory`, `IsADirectory`, `PermissionDenied`, `EscapesRoot`, `Unsupported`, `Io(code, message)`.
- **Operations named for what callers want.** `remove` succeeds when nothing is there ("make sure it is gone"), so no
  caller checks `exists` first, a check that races and costs a second call; `delete` returns `NotFound`. `createDirectory`
  makes the parents and succeeds when the directory exists. `removeTree` and `writeAtomic` replace the hand-written
  copies in the compiler, the build, `lib/portable` and the tests.
- **Synchronous first.** `Future<Result<T, FileError>>` forms come later, for code on a UI thread.

### 9. Haxe's API is a package of its own

`haxe.*` (with `haxe.ds.Option`), `sys.*`, `Std`, `Sys`, `Lambda`, `StringTools`, `DateTools` and `Reflect` move to a compatibility
package (`lib/haxe-compat`), written as adapters over `std`: Haxe's `sys.FileSystem.deleteFile` calls `std.fs` and throws
on the `Err`, as Haxe does. Code ported from Haxe depends on it; new code and the packages do not. Its behaviour is
Haxe's, so the divergences recorded in `stdlib/UPSTREAM.md` go with it.

A type the package gives a Haxe path without changing it is another name for std's type: a module holding only
`typedef Exception = Base` (with `import std.Exception as Base`) makes each spelling of `haxe.Exception` name the prelude's
`Exception` in every use, an `extends`, a `new`, a static, a `catch` and an import included (`ProgramNames.OtherName`). A
module that also declares functions or variables gives the name members of its own, Haxe's beside std's
(`haxe.io.Bytes.ofString`), so its typedef stays a typedef and `Bytes.ofString` is the module's.

It ships in the SDK, beside the standard library, at the same version (decided 2026-11-28): ported code adds it without
fetching anything, and the compiler, which builds against it until ADR 0006's gates hold, needs no registry to build.

### 10. `std.io`

Decided 2026-11-28, after `std.fs`, `std.process` and the first `std.io` had shown what streams need.

- **`Reader` and `Writer` are interfaces with default methods.** A stream implements `readRange` or `writeRange`, and
  `read`, `readAll`, `readText`, `write`, `writeText` and `flush` come from the interface, which may give a method a
  body (a default) that an implementing class can override. A stream that is both, such as an open file or a socket,
  implements both: a class extends one class but implements any number of interfaces. Abstract classes stay for what
  shares state.
- **One stream error.** A read or a write fails the same ways whatever the stream, so `Reader` and `Writer` are not
  generic, and every operation on an open stream answers `std.io.IoError`: `Closed` (the other end is gone: a pipe, a
  socket, a child's input), `TimedOut`, `Unsupported`, and `Io(code, message)` for the rest. Code that copies a file
  to a socket handles one error. What opens a stream keeps its package's error, where the cases matter: a file is
  `NotFound` or `PermissionDenied` (`FileError`), a program cannot be started (`ProcessError`).
- **Buffering is a stream of its own.** `BufferedReader` wraps a `Reader` and reads ahead, adding `readLine` and
  `readUntil`; `BufferedWriter` wraps a `Writer` and holds bytes until `flush`, which disposing of it (`scoped`) does.
  A stream holds nothing back unless it is wrapped, so a file left unclosed loses nothing.
- **The standard streams are `std.io.Stdio`'s `stdin()`, `stdout()` and `stderr()`,** the names every system uses,
  as a child's are (`child.stdin`). How a child's streams are connected is `std.process.Redirect` (`Pipe`, `Inherit`,
  `Discard`), which was `Stdio`.

### 11. `std.net`

Decided 2026-11-29, on the model `std.fs`, `std.process` and `std.io` set.

- **A connection is a stream.** `TcpStream` implements `std.io.Reader` and `Writer` (and `Disposable`): reads and writes
  fail with `IoError` like any stream's, `Closed` when the peer closed or reset the connection and `TimedOut` past the
  stream's read or write timeout (`setReadTimeout`, `setWriteTimeout`, none by default). It adds `shutdown(Read | Write |
  Both)`, `localAddress()`, `peerAddress()` and `close()`. Code that copies a file to a socket handles one error.
- **Opening keeps its own error.** `TcpStream.connect(address, timeoutSeconds)`, `TcpListener.bind(address)` and
  `UdpSocket.bind(address)` answer a `NetError`, where the cases matter: `NotFound` (a name that does not resolve),
  `ConnectionRefused`, `Unreachable`, `AddressInUse`, `AddressNotAvailable`, `PermissionDenied`, `TimedOut`,
  `Unsupported`, and `Io(code, message)` for the rest. `TcpListener.accept()` answers a `TcpStream` or an `IoError`.
- **Addresses are values.** `IpAddress` is IPv4 or IPv6 (`parse`, `toString`, `isLoopback`, `V4`/`V6` constants for
  loopback and any); `SocketAddress` is an address and a port. `Dns.resolve(name)` answers every address a name has
  (`Result<Array<IpAddress>, NetError>`), and `connect` to a name tries each in turn, as systems do. Binding port 0 picks
  a free one, which `localAddress()` reports.
- **Datagrams are not streams.** `UdpSocket` has `sendTo(buffer, offset, length, address)` and
  `receiveFrom(buffer, offset, length)` (the count and the sender), and `connect` for a fixed peer.
- **Synchronous first,** as `std.fs`: blocking calls with timeouts. `Future` forms come with the async I/O work, for code
  on a UI thread.
- **Where it runs.** On HashLink and the C backend, over a runtime module of its own (`native/runtime/net.c`:
  `getaddrinfo`, IPv6, `connect` with a timeout through `poll`), which replaced the IPv4-only socket natives. On Wasm
  `std.net` is not available, as `std.process` is not, until a host offers sockets.
- **Haxe's `sys.net.Socket` and `Host`** become adapters over `std.net` in the compatibility package (section 9), with
  Haxe's behaviour.

The names are `TcpStream`, `TcpListener` and `UdpSocket`, for what each is (`Socket` stays Haxe's). TLS is not part of
`std.net`: it is a package of its own, over a `TcpStream`, when one is made.

### 12. `std.time`

Decided 2026-11-29, for the clocks `Sys` and `haxe.Timer` read.

- **Two clocks, two kinds of value.** An `Instant` is a point on the monotonic clock: it never goes back, so it measures
  elapsed time and keeps deadlines (`Instant.now()`, `elapsed()`, `secondsSince(earlier)`, `after(seconds)`,
  `isBefore(other)`), and it means nothing across processes. The wall clock is `Clock.unixTime()`, seconds since the
  Unix epoch, which the system can set back or forward: for timestamps, not for measuring.
- **A span of time is `Float` seconds,** as every timeout in `std` already is (`Thread.wait(timeoutSeconds)`,
  `TcpStream.connect(address, timeoutSeconds)`). A `Duration` type would be one only if every timeout took it, and
  operators on it (`a + b`, `a < b`) need operator overloading on abstracts, which Haxeon does not have; it is
  reconsidered with that, for all of `std` at once.
- **CPU time and sleeping** are `Clock.processCpuTime()`, `Clock.threadCpuTime()` and `Clock.sleep(seconds)`.
- **Where it runs.** Everywhere: on HashLink and the C backend over the runtime's clocks, on both Wasm targets over the
  host's (`performance.now()` for the monotonic clock). On Wasm the CPU times are the time elapsed, as the host has no CPU
  clock, and `sleep` returns at once, as a module must not block its host's thread.
- **Calendars are not part of it.** Dates, time zones and formatting are a package of their own when one is made; Haxe's
  `Date` and `DateTools` stay in the compatibility package.
- **Haxe's `Sys.time`, `Sys.cpuTime`, `Sys.sleep` and `haxe.Timer.stamp`** keep binding the same natives themselves, as
  `Sys` does for what it shares with `std.fs` and `std.process`: importing `std` modules from `Sys` would load them into
  every program that prints.

### 13. `std.text`

Decided 2026-11-30, for what programs did with `StringBuf` and `Std.parseInt`.

- **`StringBuilder` builds text** (`append`, `appendChar`, `length`, `toString`). It is `StringBuf`'s implementation,
  moved; `StringBuf` is an abstract over it with Haxe's names, each call inlined, so the compiler's own use of it costs
  nothing more.
- **Parsing is strict and says why.** `Int.parse(text, radix)` and `Float.parse(text)` (section 26; first written as
  `Numbers.parseInt` and `Numbers.parseFloat`) take the whole text as the number, with no space around it, and answer `Result<_, ParseError>`: `Empty`, `Invalid(at)`, `OutOfRange`.
  Haxe's `Std.parseInt` and `Std.parseFloat`, which read a number's prefix and answer null or NaN, stay as Haxe has them.
- **`Numbers.fixed(value, digits)`** writes a fixed count of decimals, which Haxe has no call for; interpolation keeps the
  shortest exact form for the rest.
- **`Format` lays text out** (decided 2026-11-30): `padStart`, `padEnd` and `center` to a width in code units, `grouped`
  for thousands separators and `hex`, composing with interpolation rather than a format-string language of their own.
- **Not yet:** Unicode beyond code units (code points, grapheme clusters, case folding), which waits for the string
  representation work.

### 14. `std.collections`

Decided 2026-11-30, beside the built-in `Array` and `Map`.

- **Keyed by value:** `HashMap<K:Hashable, V>` and `Set<T:Hashable>`, whose keys compare through `Hashable`, so a struct is
  a key as a `String` is; `Map` keys a class by identity. `Set` is over `HashMap`, sharing its hashing and order.
- **`Deque<T>`** is a ring that doubles when full: constant-time `pushFront`, `pushBack`, `popFront` and `popBack`, the
  queue and the stack in one.
- **In order,** over `Comparable` (decided 2026-11-30): `SortedMap<K:Comparable, V>`, its keys sorted in an array and
  found by binary search, with `floor` and `ceiling`; `PriorityQueue<T:Comparable>`, a binary heap taking the least first.
- **Not yet:** Haxe's `haxe.ds.List` and `Vector`, which are not supported yet.

### 15. `std.random`

Decided 2026-11-30, for what `Std.random` could not do.

- **A generator is a value, seeded:** `new Random(seed)` gives the same values on every target, for tests, simulations and
  procedural content; `Random.fromEntropy()` seeds one from the clocks. There is no global generator: code that needs
  randomness is given one.
- **xoshiro128**,** seeded by splitmix32: 32-bit operations, so every backend computes it alike, and a test pins its
  output to an independent implementation's.
- **Calls cover the common cases:** `nextInt`, `float`, `int(limit)`, `range(min, max)`, `bool`, `pick`, `shuffle`.
- **Not for cryptography.** Secure random bytes come from the system, in a package of their own with the rest of
  cryptography.

### 16. `std.encoding`

Decided 2026-11-30, for the codecs spread over `haxe.crypto` and hand-written escapes.

- **Base64** (RFC 4648), standard and URL-safe, padding optional on writing and read either way: `Base64.encode` and
  `Base64.decode`, the latter answering `Result<Bytes, DecodeError>`. It is `haxe.crypto.Base64`'s implementation, moved;
  Haxe's class is the adapter that throws.
- **URL components** (RFC 3986): `Url.encodeComponent` and `Url.decodeComponent`, which checks the escapes and the UTF-8.
- **One error for decoders:** `DecodeError` (`Invalid(at)`, `Truncated`, `NotUtf8`).
- **Hexadecimal stays with bytes** (`toHex`, `ofHex`), and typed JSON and MessagePack are `std.wire`'s; hashing and
  ciphers are cryptography, a package of its own.

### 17. Dates: `std.time.DateTime`

Decided 2026-11-30, beside section 12's clocks.

- **A point in time in UTC with its calendar fields,** on the proleptic Gregorian calendar for every year: `of(year,
  month, day, ...)` and `parseIso(text)` answer `Result<DateTime, DateError>` (`Invalid(at)`, `OutOfRange(field)`);
  `toIso()` writes ISO 8601. It is an abstract over Unix seconds, so it costs nothing to pass, orders as the seconds do,
  and is exact to the millisecond.
- **Offsets are read, not kept:** text with `+01:00` is converted to UTC. Time zones and local time are a package of their
  own when one is made; Haxe's `Date` keeps local time as Haxe has it.

### 18. Channels: `std.thread.Channel`

Decided 2026-11-30, over `std.thread`'s `Condition`.

- **Threads pass messages** through `Channel<T>`: unbounded, or bounded so a sender waits while it is full. `send`,
  `receive` (with a timeout), `trySend`, `tryReceive` and `close` answer `Result<_, ChannelError>` (`Closed`, `Full`,
  `Empty`, `TimedOut`); values sent before `close` are still received.
- **One condition** guards the queue: every change broadcasts, so a channel has no lock order to get wrong. Like the rest
  of `std.thread`, it is not available on Wasm.

### 19. Command-line arguments: `std.process.ArgumentParser`

Decided 2026-11-30, for the tools that each parsed `Environment.arguments()` by hand.

- **A program declares** its flags (`--verbose`, `-v`), options with a value and a fallback (`--output path`,
  `--output=path`, `-o path`) and positional arguments, and `parse` answers `Result<ParsedArguments, ArgumentError>`:
  `HelpRequested`, `Unknown`, `MissingValue`, `UnexpectedValue`, `MissingPositional`, `Extra`. `--` ends the options.
- **`help()` is written from the declarations,** so usage and descriptions cannot drift from what is parsed.
- **It runs everywhere,** Wasm included: it reads the arguments it is given, and only `Environment.arguments()`, which
  supplies them natively, is the host process's.
- **Not yet:** subcommands, repeated options and combined short flags (`-vx`).

### 20. Logging: `std.log`

Decided 2026-11-30, for programs that each printed their own diagnostics with `trace` or a hand-rolled prefix.

- **A logger has a name and a level, and writes records to a sink.** A `Record` holds its time, level, logger name,
  message and fields; `Level` is `Debug`, `Info`, `Warn` and `Error`, ordered through `Comparable`.
- **Fields are text,** written `key=value` beside the message: a structured value is the caller's to format, as
  interpolation does, so the record's shape is the same on every target and in every sink.
- **The process's sink and level are read when a logger writes,** not when it is made, so loggers made at a module's top
  follow what `main` configures. The sink starts as `TextSink` on the standard error and the level as `Info`.
- **Logging never fails the caller:** a sink that cannot write drops the record, and `Sink.write` answers nothing.
- **Not yet:** a JSON sink, per-name levels and an asynchronous sink.

### 21. Methods of the built-in types: `std.builtin`

Decided 2026-11-30, so that `std` stops calling `StringTools`, and a method a built-in type lacks is added in Haxe.

- **A built-in type's methods the compiler does not implement are Haxe functions** in `std.builtin`: `StringMethods`,
  `ArrayMethods` and `MapMethods` (moved from `haxeon`). A call `text.startsWith(prefix)` is typed as
  `StringMethods.startsWith(text, prefix)`. Programs call the methods, never the classes. The compiler's table of them
  (`BuiltinMethods`) is checked against the modules' functions by a compiler test. A type's methods may span modules: the
  scanner loads a module where a source calls one of its methods, so `writeUtf8`, which takes a `Span`, is
  `StringSpanMethods`', and the span types load only with a call of it, not with every program's String methods.
- **`String` gains** `startsWith`, `endsWith`, `trim`, `trimStart`, `trimEnd`, `replace` (every occurrence), `padStart`,
  `padEnd`, `repeat`, `isEmpty` and `lines`. They count code units, as `length` does; padding cuts the last copy of its
  fill to reach the width exactly, as JavaScript's does, and `Format`'s own padding functions go. Whitespace is a space,
  a tab, a line feed, a vertical tab, a form feed or a carriage return. A misuse throws: `replace` of an empty string, an
  empty fill, a negative `repeat` count.
- **`StringTools` is the compatibility package's.** The standard library stops calling it in the same change.

### 22. Iteration methods

Decided 2026-11-30, so that `std` stops calling `Lambda`, and searching or folding a collection reads as a method of it.

- **An array has the eager methods** beside `map` and `filter`: `fold`, `any`, `all`, `count`, `find`, `findIndex` and
  `flatMap`, in `std.builtin.ArrayMethods`.
- **An iterator has the same methods,** in `std.builtin.IteratorMethods`: `map` and `filter` are lazy and answer an
  iterator, `fold`, `any`, `all`, `count`, `find` and `toArray` run it to its end, or for `any`, `all` and `find`, until
  they know. A collection of its own reaches them through its `iterator()`. An iterator is what `for` reads as one: a
  structure of `hasNext` and `next`, or a class or interface with those methods, unless it declares a method of the name.
- **A method that answers an iterator answers a class of its own,** such as `text.codePoints()`'s `CodePointIterator`, not
  a structure of closures: a class is one object, called directly; a structure is an object and its closures, called
  through them.
- **`any` and `all`, not `exists` and `foreach`:** the pair says what each answers. `find` answers `Null<T>`, as an absent
  value is (section 3).
- **`Lambda` is the compatibility package's.** The standard library stops calling it in the same change.
- **The methods are the type's own** (decided 2026-12-06): each comes before a static extension of its name, as a member
  does in Haxe, whether the compiler implements it or it is written in Haxe. They first gave way to extensions, so that
  ported `using Lambda` code kept `Lambda.fold`; that made `"a".toUpperCase()` call a `using` extension of the name, and
  made which one a call reaches depend on how the method is implemented. Code that meant `Lambda.fold` fails to type, and
  the error names the extension.

### 23. Tests: `std.test`

Decided 2026-11-30, in place of `utest`, which goes: the standard library keeps no test framework shaped by another
language, and nothing depended on it.

- **A test is a function** marked `@:test`, at the top of a module of a package's tests project: `@:test function
  parsesEmptyInput():Void`. It takes no arguments and answers nothing. There is no test class, registration or naming
  rule.
- **`haxeon test` finds and runs them.** When the tests project names no entry, the command reads its sources for
  `@:test` functions and writes an entry that runs each (`std.test.TestCommand.main`), by module and in declaration order; a
  project that names an entry runs it, as before. After `--`, `--filter TEXT` runs the tests whose `module.function`
  holds the text. The exit status is 1 when a test fails.
- **Expectations do not stop a test:** `Expect.that(condition, message)`, `Expect.equal(actual, expected)` (an
  `Equatable` value; a failure writes both), `Expect.ok(result)` and `Expect.err(result)` (answering the value or the
  error), `Expect.throws(action)` and `Expect.fail(message)`. Each failure records where it was asked (a
  `SourceLocation`); a test fails when one of its expectations does or it throws, and the next test runs either way.
- **Setup is code:** a fixture is a function the test calls, and what must be released is a scoped `Disposable`. There
  are no hooks.
- **The compiler gives no test its own rule:** the entry is source the command writes, so `@:discoverMethods`, which
  `utest` needed, goes with it.
- **Not yet:** asynchronous tests (a test answering a `Future`), a machine-readable report, sharding.

### 24. Numbers: methods and `std.math`

Decided 2026-11-30, so that `std` stops calling `Math` and `Std.int`, which are Haxe's.

- **A number's operations are its methods,** in `std.builtin.IntMethods` and `FloatMethods`: `abs`, `min`, `max`,
  `clamp` and `sign` on an `Int`; on a `Float` those but `sign`, and `floor`, `ceil`, `round`, `truncate`, `sqrt`, `pow`,
  `exp`, `log`, `sin`, `cos`, `tan`, `atan2`, `isNaN` and `isFinite`. The constants (`PI`, `E`, the infinities, `NaN`)
  are `Float`'s own (section 26); they were first `std.math.Constants`, while a built-in type took no statics.
- **Rounding keeps a `Float`:** `floor`, `ceil`, `round` and `truncate` answer a whole `Float`, exact for every value
  however large, and `toInt()` is the one conversion to an `Int`: toward zero, a value beyond the range giving the
  nearest bound and NaN giving 0, so every `Float` has one answer. `value.floor().toInt()` says both steps.
- **`Math` and `Std.int` are the compatibility package's.** The standard library stops calling them in the same change.
- **A built-in type's methods are found from the value's static type,** decided 2026-12-03. A `Dynamic` value has only
  its own fields, so `value.abs()` on a `Dynamic` reads a field named `abs` and never calls `IntMethods.abs`; a program
  casts to the type first. The compiler warns where a call on a `Dynamic` names one of these methods, and a missing
  field fails with an error naming the field and the value's type, not a null access. It is not an error, since a
  `Dynamic` object may have a field of that name. Finding the methods at run time is rejected: every program would load
  every method module by name, and each backend would carry a table of them, to serve `Dynamic`, which this ADR moves
  to the compatibility package.
- **`Std.string` and `Std.isOfType`:** these are replaced by the language itself; see section 25.

### 25. Type tests and text conversion: `is` and interpolation

Decided 2026-12-01, so that `std` stops calling `Std.isOfType` and `Std.string`.

- **`value is Type`** tests a value's type at run time. It answers what `Std.isOfType(value, Type)` answers, through
  the same check: subclasses and interfaces count, generic arguments are erased, and an abstract has no run-time type
  to test. It binds as tightly as `==`. `is` is a word only between a value and a type name, so it stays usable as a
  name.
- **Interpolation converts to text:** `'$value'`, or `'${expression}'`. This is the one conversion. A type's own
  `toString()` is what interpolation calls, so nothing else is needed.
- **`Std` is the compatibility package's,** with `isOfType` and `string` defined by the same machinery. The lenient
  `Std.parseInt` and `Std.parseFloat` stay there as well (section 13).
- **`std.reflect` stays minimal.** It holds only what a program cannot write another way: reading and writing fields
  by name, for the wire formats. A `Type`-style registry of classes by name is not part of it.

### 26. The number types are built-in, and own their parsing and constants

Accepted 2026-12-08. Amends sections 4 (the `std.math` row), 13 and 24, which disagreed with section 7: section 7 has
`Int.parse(s)`, section 13 put parsing in `std.text.Numbers`, and section 24 put the constants in `std.math.Constants`,
both because a built-in type took no statics of its own. The row in section 4 predates ADR 0024, which made `Int32` be
`Int`.

- **Every number type is a built-in name, with no package:** `Int`, `Float`, `Int64`, and ADR 0024's sized scalars
  (`Int8` to `UInt64`, `Float32`). `Int64` joins them. Haxe made it a library type for its targets without 64-bit
  integers; every Haxeon target has them, and the typer and `std.builtin.Int64Methods` already treat it as built-in,
  so only its name was a library's. `haxe.Int64` becomes the compatibility package's name for it (section 9), with
  Haxe's static helpers (`make`, `ofInt`, `toInt`, `parseString`, ...) for ported code and for the compiler's own
  stock-Haxe build.
- **A built-in type has statics,** declared in its `std.builtin` class beside its methods and marked `@:onType`: a call
  `Int64.parse(text)` is typed as `Int64Methods.parse(text)`, as `value.abs()` is typed as `Int64Methods.abs(value)`.
  The compiler's table of built-in members (`BuiltinMethods`) lists them, checked against the modules as the methods
  are.
- **Parsing is the type's:** `Int.parse(text, radix = 10)`, `Int64.parse(text, radix = 10)` and `Float.parse(text)`
  answer `Result<_, ParseError>` with section 13's rules. `std.text.Numbers` keeps the formatting (`fixed`), and its
  `parseInt`, `parseInt64` and `parseFloat` go, with no aliases. Haxe's `Int64.parseString` throws `Exception` with the
  parse error (ADR 0033 decision 4), through `Int64.parse`: one parser on every target, in place of a native on each
  runtime.
- **Constants are the type's:** `Float.PI`, `Float.E`, `Float.POSITIVE_INFINITY`, `Float.NEGATIVE_INFINITY`,
  `Float.NaN`, and `MIN` and `MAX` on each integer type. `std.math.Constants` goes.
- **`std.math` keeps only functions with no receiver** (section 7's `max(a, b)`); with none left, the package goes.

Steps: built-in statics in the typer; `Int64` a built-in name and `haxe.Int64` the compatibility package's; parsing and
constants moved, with their callers, and `std.math` deleted. Done; ADR 0033 step 4 builds on it.

## Migration

The compiler's source must keep compiling with stock Haxe until the gates of
[ADR 0006](0006-haxeon-only-compiler-source.md) hold, and a self-hosted build compiles that source against Haxeon's
standard library. Haxe's API therefore keeps working, as the compatibility package, for as long as the compiler uses it.
The order:

1. **One table of the names the compiler knows.** The compiler names about 130 standard-library declarations in string
   literals (`haxe.io.Bytes`, `haxe.Rest`, `haxeon.async.Future`, ...). They are gathered into one table first, so each
   later move changes the table, not the compiler. Done: `compiler.core.StdlibNames`, which a compiler test checks
   against the standard library's declarations.
2. **`std.fs`**, built beside today's API and tested on HashLink and both Wasm targets; `haxeon.filesystem` folds into it
   (`Root`), and the package is deleted.
3. **The other `std` packages**, one domain per change, each with its documentation required (as the standard library's
   is today). A module moves, it is not copied: its old name becomes an adapter in the compatibility package in the same
   change.
4. **The packages, templates and site** move to `std`, package by package.
5. **The prelude becomes the implicit import** of section 2, the root package empties, and the prefix is reserved, once
   nothing outside the compatibility package uses the old names. The prelude part is done: its declarations are in `std`
   (`std.Result`, `std.Exception`, ...) and every module sees them last (`StdlibNames.PRELUDE`). The root package empties
   as Haxe's API moves to the compatibility package (section 9).
6. **The compiler** moves off the compatibility package after ADR 0006's gates.

## Open questions

- The first-party packages (`haxeon.ui`, `haxeon.gpu`, `haxeon.audio`, ...) carry the brand too. They are packages, not
  the standard library, and this ADR leaves their names as they are.
- `Dynamic` and reflection: which of `Reflect`'s field operations `std.reflect` keeps (section 25 keeps it minimal).
- When non-null by default (section 3's prerequisite) lands, against this migration: it changes the meaning of existing
  code, so it is a decision of its own.

## Consequences

- One prefix, one place per domain, one error style, one way to say a value may be absent, and one way to do each thing; a module's documentation says what a
  target lacks without a `sys`.
- Haxe code no longer compiles against the standard library alone: it adds the compatibility package. Migration pages on
  the site say which `std` API replaces each Haxe one.
- The move touches every import in the packages, the templates and the site, and is done once, in the order above.
