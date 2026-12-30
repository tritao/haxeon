# Reference

Look up Haxeon language features, commands, libraries and target behavior.

## Language

- [Language support](LANGUAGE_SUPPORT.md) lists supported Haxe features and differences from stock Haxe.
- [Iteration](ITERATION.md) describes what can be used in a loop or passed as an iterable.
- [Structural equality](STRUCTURAL_EQUALITY.md) explains how to declare value equality and hashing.
- [Scoped cleanup](SCOPED_CLEANUP.md) explains when `scoped` values and `defer` actions are cleaned up.
- [Key paths](KEY_PATHS.md) explains how to refer to stored fields with compiler-checked paths.

## Tools

- [CLI](CLI.md) lists the commands for creating, building and running projects.
- [Editor, LSP, and Playground](EDITOR_AND_LSP.md) describes `haxeon lsp`, the VS Code extension, and the WebAssembly playground.
- [Tests](TESTS.md) explains how a package's `@:test` functions are found and run by `haxeon test`, and what `std.test.Expect` checks.
- [Error codes](ERRORS.md) explains diagnostic messages and lists the compiler codes.
- [Manifest](MANIFEST.md) describes the settings in `haxeon.toml` and `haxeon.json`.
- [Releases](RELEASES.md) explains how to install a release and what it contains.
- [Profiling](PROFILING.md) explains how to record and read profiles.

## Libraries

### Data & text

- [Collections](COLLECTIONS.md) explains the maps and sets keyed by value and the deque of `std.collections`.
- [Numbers](NUMBERS.md) explains the methods of an `Int` and a `Float` (rounding, conversion, powers, trigonometry) and their constants.
- [Text](TEXT.md) explains how to build text a part at a time and read and write numbers as text with `std.text`.
- [Bytes](BYTES.md) explains how to read and write bytes in place and build them with `std.bytes`.
- [Encodings](ENCODING.md) explains Base64 and URL components with `std.encoding`.
- [Dates and times](DATES.md) explains UTC dates and times and ISO 8601 with `std.time.DateTime`.
- [Time](TIME.md) explains how to measure elapsed time, keep deadlines, read the wall clock and sleep with `std.time`.
- [Random numbers](RANDOM.md) explains the seeded generator of `std.random`, the same on every target.

### System & I/O

- [Files and directories](FILES.md) explains how to read, write and remove files with `std.fs`.
- [Streams](IO.md) explains how to read and write a source or sink of bytes a part at a time with `std.io`, the standard input, output and error included.
- [Networking](NET.md) explains how to open TCP connections and listeners and send UDP datagrams with `std.net`.
- [Processes](PROCESSES.md) explains how to run programs and read what they write with `std.process`.
- [Command-line arguments](ARGUMENTS.md) explains how a program reads its flags, options and arguments with `std.process.ArgumentParser`.
- [Logging](LOGGING.md) explains how to write records by level and logger name to a sink with `std.log`.
- [Arenas](ARENAS.md) explains how to allocate scratch bytes, integers and floats without the collector and give them back at once with `std.memory.Arena`.
- [Native call runtime](C_HEADER_FFI.md#native-call-runtime) explains how to open a shared library and call its C functions with `std.ffi`.

### Concurrency & services

- [Futures and promises](ASYNC.md) explains how to publish, observe and cancel an eventual result.
- [Threads](THREADS.md) explains how to run work on threads and share state between them with `std.thread`.
- [JSON](JSON.md) explains how to read JSON text into values, a token at a time or as a tree, and write it with `std.json`.
- [JSON wire format](JSON_WIRE.md) explains how to encode and decode typed values as JSON.
- [MessagePack](MESSAGEPACK.md) describes the codec, framing and schema descriptors.
- [RPC](RPC.md) explains how to declare and call typed remote methods.

### Shaders

- [Writing shaders](WRITING_SHADERS.md) describes shader modules and their build settings.

## Packages

- [First-party packages](PACKAGES.md) lists Haxeon's first-party packages, their platforms, and key dependencies.

## Platforms and runtime

- [Live patching](LIVE_PATCHING.md) explains which edits apply to a running app and which require a reload.
- [Android](ANDROID.md) explains how to build, run and live-edit an Android app.
- [WebAssembly](WASM_BACKEND.md) describes the Wasm targets, their limits and how to host them.

## C, C++ and Rust interop

- [Calling a C or C++ library](../guides/04-calling-c-and-cpp.md) walks through building and calling a native library.
- [Calling a Rust library](../guides/07-calling-rust.md) walks through building and calling a Rust crate via C ABI bindings.
- [C and C++ header import](C_HEADER_FFI.md) explains how to import, call and audit C and C++ headers.
- [Native memory](NATIVE_MEMORY.md) explains native values, pointers and ownership.
