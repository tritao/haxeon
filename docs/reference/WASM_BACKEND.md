# WebAssembly

## Executable targets

- `wasm32` stores managed values in WebAssembly linear memory and exports `main` and `memory` by default.
- `wasm-gc` uses the engine's WebAssembly GC. It exports `main` and only needs
  linear memory when native bindings require it.

Build either target from your project directory. For an app, enable `web` in `[app].platforms`:

```sh
haxeon build --target wasm32
haxeon build --target wasm-gc
```

Normal `haxeon build` runs for `wasm32` and `wasm-gc` automatically supply the SDK-managed web runner and its
exports. Run `haxeon create . --eject web` only when using `--compiler-only` or customizing `web/index.html` and
`web/exports.txt` (for example, when your page reads additional exported symbols such as `Main.renderedCount`). When
customizing the page, keep `web/index.html` and `web/exports.txt` in sync; the compiler reads extra exports only from
your project's `web/exports.txt`, not from the SDK-managed copy.

For an app, serve `build/web/wasm32/` or `build/web/wasm-gc/`
over HTTP and open its `index.html`; `haxeon run` does not launch a Wasm target. The Wasm GC bundle needs a
browser with WebAssembly GC support. See [Shipping](../guides/05-shipping.md#the-web) for bundle contents
and when native packages need Emscripten. For a standalone module, provide the imports it
requires and call its exported `main`. The [Haxe migration example](../coming-from/haxe.md) shows a module
run from Node.

Use `--build-mode release` to omit development patch metadata from a distributed build.
Both targets define `wasm` for conditional compilation. Wasm32 also defines `wasm32` and
Wasm GC defines `wasmgc`. Use `wasm-gc`, with the hyphen, for the project target.

Both targets support objects and inheritance, enums, arrays, maps, iterators, closures, dynamic values,
strings, bytes and exceptions. Unsupported operations and native signatures produce a compile error.

Strings are UTF-8, and their positions are code point boundaries, as on the other targets ([TEXT.md](TEXT.md)).
`haxe.io.Bytes` still counts bytes. `EReg` reports UTF-16 match positions and
consumes whole Unicode scalars.

## Standard library on Wasm

Where HashLink calls a native runtime, the Wasm stdlib substitutes Haxe code
under `#if wasm`, shared by both targets:

- `std.fs` (and so `sys.io.File` and `sys.FileSystem`,
  which run on it) and the `Sys` path operations use
  `runtime.MemoryFileSystem`, a session-only in-memory store that a
  host-backed store can later replace. Failures are the same `FileError`s,
  and the same thrown messages, as on native targets.
- `EReg` runs on `std.regex`, as on every target; syntax that engine refuses
  throws when the pattern is compiled.
- `Std.random` is a fixed-seed xorshift generator; `Reflect.compare` follows
  `hl_dyn_compare` for null, strings, numbers and booleans.
- `hl.Gc` is not available. On wasm32, `std.memory.Collector` collects
  (`collect`, `collectFully`) and counts its collections; its other controls and
  counters are HashLink's. On Wasm GC, which leaves collection to the engine,
  importing it is a compile error. `Sys.getEnv` returns
  null, `Sys.systemName` is `"Web"`, and `Sys.executablePath` is empty.

- `std.code`'s module loading and `std.ffi` are not available: they load HashLink modules and shared libraries, and
  importing them is a compile error. `std.code`'s plugin slot, which takes any `Plugin`, is.
- `std.thread` is not available: importing it is a compile error. Haxe's
  `sys.thread` keeps single-threaded stand-ins instead. `Thread.create` runs its
  closure to completion before it returns, so the program sees the effects the
  thread would eventually have; `Tls` keeps a separate value for each such
  thread; `Mutex` has nothing to exclude. `Lock` counts releases, and a wait
  with nothing to consume cannot be satisfied by any other thread, so it times
  out at once or, without a timeout, throws instead of hanging. `Condition`
  behaves the same way: `signal` and `broadcast` do nothing, `timedWait` times
  out, and `wait` throws. A thread closure that waits on something the
  creating code does only afterwards therefore fails on Wasm.
- `Sys.exit` calls the host's `std.sys_exit`, which must unwind the guest.
  `haxeon-host.js` throws `HaxeonWasmHost.HaxeonExit` carrying the status; the
  guest's own `try`/`catch` never sees it.
- An exception that escapes the guest reaches the host as the guest's exception
  tag (`__haxeon_exception`). Every guest exports `runtime.wasm.Uncaught`'s
  `text`, `byteLength` and `byteAt`, so a host reads an exception's message or a
  thrown string without imports; `HaxeonWasmHost.uncaughtText(exports, error)`
  gives what HashLink prints, `Uncaught exception: <message>`. The test runner
  prints it, and an app's `main` and frame loop rethrow it as a JavaScript
  `Error` with that message.
- Wasm has no way for a guest to read its own stack, so `Exception.stack` and
  `CallStack` are empty unless the module is compiled with `--wasm-host-stacks`.
  The module then imports `haxeon_host.stack_capture` and `stack_byte`: the
  host names the stack when an exception is made, from the module's name
  section, and the guest reads it a byte at a time. Frames are `Class.method`
  without file or line, and the uncaught report lists them as HashLink does.
  `haxeon-host.js` implements both; `haxeon test` and development builds of
  web apps turn the option on. A bare engine such as the Wasmtime CLI cannot
  supply the imports, so leave the option off for it.
- `Reflect.deleteField` on a compiled class or record resets the field to null
  (zero for numbers) and reports success, as HashLink does; only dynamic
  objects actually lose the field.

`sys.io.Process` and `Sys.command` remain unsupported.

## Host ABI

A Wasm guest and its host meet only at C-ABI functions: every import and
export argument is a Wasm32 C ABI scalar or an address in linear memory.
Neither backend's value layout crosses the boundary, so one host serves both
the wasm32 and wasm-gc targets.

- `HaxeonHost` declares the host services (`print`,
  `write_bytes`, `flush_output`, `date_now`, `date_timezone_offset`, `argument_count`, `argument`,
  `callback_create`, `callback_close`). The compiler registers it for Wasm targets; `trace`
  (which prints Haxe's `File.hx:line: message` lines), `Sys.print`, `std.io.Stdio`'s output and error
  (and so `Sys.stdout()` and `Sys.stderr()`), `Sys.args()` and `Date` use it.
  `print(text)` takes a NUL-terminated UTF-8 string for stdout.
  `write_bytes(pointer, length, error)` takes `length` raw bytes of linear memory for stdout (`error` 0) or stderr
  (1): they need not be text, a UTF-8 character may be split between calls, and a host that keeps them copies them
  before returning. `haxeon-host.js` passes them on as bytes, or decodes them as a UTF-8 stream where it hands on lines.
  `flush_output(error)` publishes an unterminated line on that stream.
  `Sys.args()` returns the strings the host passes (`haxeon-host.js`'s `args` option); on wasm-gc it is
  empty, since the strings would need linear memory.
- The scalar `std` (`sys_time`, `sys_exit`, …) and `haxeon_runtime` math
  imports remain.
- C functions bound through HXI follow the Wasm32 C ABI as clang and
  Emscripten implement it: a record holding a single scalar
  travels as that scalar, other records by address, a record result through
  a leading result address, and C floats as `f32`. Wasm32 passes addresses of
  its own data; Wasm GC uses scratch memory for supported transfers, including strings and byte slices.
- Native callbacks: each HXI callback type gets an `@:expose`d entry function
  taking a closure id and the C arguments. `runtime.wasm.Callbacks` keeps the
  closures and asks the host for a function-table entry through
  `HaxeonHost.callback_create(entry, signature, id)`; the table entry forwards
  native calls to the entry with the id. A callback handle is that table
  index on both backends.
- Functions declared `@:keep` survive dead-code elimination; `@:expose`
  functions are also exported under their names.

`haxeon-host.js` is the host side for a guest that shares
memory with an Emscripten module: it checks the memory contracts, implements
the services above, and forwards the guest's other imports to the Emscripten
module's C exports. Its optional `print` and `printError` callbacks receive
stdout and stderr lines respectively; defaults are `console.log` and
`console.error`. The streams buffer separately, and `flush()` emits pending
text without requiring a newline. An embedder that wants the bytes themselves
passes synchronous `write` and `writeError` sinks instead, which skip decoding
and line splitting.

### Host-owned memory

Both targets can share host-owned linear memory. Compare the guest's `haxeon.memory.contract` custom
section with the host's memory contract before calling the guest. The host memory must match the
module's sharing mode and limits. Shared memory can be used by native code such as pthreads or
AudioWorklets. Haxe code still runs on one thread.

### Runtime-neutral profile

The optional Wasm32 runtime-neutral profile is for hosts that meter execution without WebAssembly
exception handling. The host supplies `haxeon_host.fuel_charge: () -> i32` and returns 1 to
continue or 0 to stop execution. Instantiation runs the module's start function and needs a budget
of its own. Fuel exhaustion and uncaught guest exceptions trap at the host boundary. This profile is
a direct compiler option. The project CLI does not expose it.

## Limits

- `wasm64` is unsupported. Both targets reject HXI interfaces with 64-bit pointers.
- Wasm GC supports a smaller set of native signatures than Wasm32. It supports scalar C imports
  and copies HXI scalar out parameters and declared byte slices through guest memory. Other
  aggregate and raw-memory API forms can be rejected.
- File operations use in-memory storage. External processes and concurrent Haxe threads are unavailable.
