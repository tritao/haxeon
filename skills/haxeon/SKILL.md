---
name: haxeon
description: Work on Haxeon .hx code, haxeon.toml/haxeon.json projects, Immix GC or performance tuning, GPU/Canvas/UI, Wasm/AOT/Android builds, HXI native bindings, wire/RPC contracts, or live reload.
---

# Haxeon for Haxe 4 developers

## Fast loop: orient → implement → verify

1. **Orient at the consumer.** Check `haxeon --version`, entry, roots, dependencies, target, defines, `nullSafety` and `closureParameters`. Libraries and tests have their own policies. Use the matching SDK and VM; settle discrepancies against that revision's source and tests.
2. **Implement against a warm worker.** Run `haxeon check -W error -v quiet --diagnostic-format=short --color=never` for `File.hx:L:C: CODE: message`, not `--json`. Use `-v detailed` for time and functions retyped. For stateful apps keep `haxeon run --watch` open.
3. **Verify through a consumer that reaches the change.** Match production `--target` and `--define`. Run `haxeon fmt --check FILE`, `haxeon lint FILE`, then build and exercise the changed path. `check` can miss unreachable modules; `haxeon probe.hx` doesn't reproduce project policy.

- **Tests:** `haxeon test` uses the separate `tests/` project. Without a test entry, use module-level `@:test function decimal():Void Expect.equal(Int.parse("09").unwrap(), 9);` with `import std.test.Expect;` (actual first).
  - Host loop: `haxeon test --watch -- --filter decimal`. For a workspace use `haxeon workspace test` (cached). To isolate optimizer regressions compare `haxeon test --no-inline`.
  - Desktop `UiHost`: `haxeon run -- --frames=10 --capture=DIR`; add `--capture-allocations` or `--input-script=PATH` after `--`. Inspect `DIR/frame-metrics.json`. Headless Linux: prefix `xvfb-run -a`; screenshots need X11 and ImageMagick `import`.
- **Reuse:** typed lint and the language server can reuse the check session. Build workers are separate, keyed by project, build root, output and target; run/test reuse builds. Idle timeout: `HAXEON_COMPILER_IDLE_SECONDS` (90 by default); watch pings its workers.
  - Keep non-live disk caches between edits: `--build-cache=DIR`, compilation units `HAXEON_UNIT_CACHE` (`--unit-cache` is compiler-internal). Live history uses `<output>.live.state`. Use `haxeon build --timings` before clearing caches.

## Projects and targets

- `haxeon create demo -t console` writes TOML. Keep one manifest; equivalent minimal JSON: `{"entry":"Main"}` with `src/Main.hx`. Libraries omit `entry`. Preview `haxeon migrate --dry-run`; migration removes the JSON.
- **Workspaces:** `members = ["core/**"]` in `NAME.workspace.toml` registers the libraries it finds, and manifests with `[test]` as test projects. Packages then write `dependencies = ["geokit"]` (or `geokit = "workspace"` in a table) and inherit `[defaults]`, including `closureParameters` and `[defaults.lint]` `preset`/`enable`/`disable`; leave out what repeats a default. A top-level `name` is short for `[package]` with a name alone.
- `sourceRoots` defaults to `["src"]`. A scoped dependency root's files belong to the package and may declare it without its directories (`package pkg;` in `X.hx` is `pkg.X`); a file that declares no package is `X`. For a multi-package tree set `scopeSourceRoots = false` or list exceptions in `unscopedSourceRoots`.
- In `[dependencies]`, registry keys use the short name (`gpu = "^0.3"`, `ui = "^0.3"`); local paths are manifest-relative and keys match `package.name` (`haxeon-gpu = { path = "../gpu" }`).
- Also supported: `git` + `rev`, or cached pure-Haxe `haxelib` + exact `version`. `haxeon install` writes `haxeon.lock`; `haxeon install --locked` verifies; `haxeon update` re-resolves. An `app` gets managed runners; `haxeon create . --eject windows` to customize one.

| Project target / build | `#if` and `@:only(...)` names | Verify on the actual backend |
|---|---|---|
| `host` development | `hl` | Desktop JIT. Use the bundled VM, not a system `hl`. |
| `host` release | `hl`, `hlc` | `haxeon build --build-mode release` compiles C ahead of time. Exercise that executable; `--target hl` and `--target hlc` are invalid. |
| `android` | `hl` | `haxeon run --target android --watch` uses the Android debug host; `--restart` and `--strict-live` are desktop options. |
| `wasm32` | `wasm`, `wasm32` | `--wasm-memory-stats`; `std.memory.Collector` has only `collect`, `collectFully`, `collections`. |
| `wasm-gc` | `wasm`, `wasmgc` | `--wasm-gc-allocation-count`; engine GC, no `Collector`; `Sys.args()` is empty. |

- **Web:** set app and dependency `platforms` to include `"web"`, not `"wasm32"` or `"wasm"`. Gate unsupported providers here, before typing. Use pre-generated HXI; check with `--profile=portable-abi32`.
- `haxeon build --target wasm-gc` or `--target wasm32`, not `run`. Serve `build/web/<target>/` over HTTP for apps. Export with `@:expose` or list names in an ejected runner's `web/exports.txt`.
- `haxeon test --target wasm32 -- --filter NAME` runs under Node; both Wasm targets accept only `--filter`/`-f` after `--`. Development web apps/tests get compiler flag `--wasm-host-stacks` automatically.
- **Wasm limits:** files are in memory, `Watcher.open()` reports unsupported, array `reserve` is ignored. Guard imports and calls to `Thread`, `ThreadLocal`, processes, `FileLock`, sockets, `SecureRandom` and dynamic libraries with `#if !wasm`. Locks, `Guarded`, `Once` and `Channel` compile single-threaded.
- Share with stock Haxe via `#if haxeon`; run both compilers. For platform-specific declarations use `@:only(hl)` or another backend name.

## APIs and construction

- Prefer module functions, including `function main():Void`. `import pack.Mod;` enables `Mod.fn()`. Resolve ambiguous secondary types (E1029) with `import native.Types.Kind;` or `import native.Types as Native;` and `Native.Kind`.
- `internal` scopes types and members to a **manifest package**, not a namespace. Grant tests access via `package.friends`; keep internal types out of public signatures.
- Interface bodies supply defaults for classes and structs; resolve competing defaults explicitly. **Enums implement every method**, even those with defaults. `T:Reference` gives identity; use `Reference` as a bound or interface parent, not a variable type.
- Fix inference at empty collections, null-only returns and mutually dependent fields, or supply the callee's own arguments: `make<String>()`, `result.map<String>(f)`.
- **Calls:** after a positional prefix name arguments in declaration order, skipping defaults: `area(2, scale: 10)` or `area(2, scale:)` for local `scale`. Works on declared calls including enum cases, not arbitrary function values.
- **Initializers:** `new Config { b = 2, a = 1 }` assigns writable fields or properties in written order after construction. Any order; omit `()` for zero args. Subclasses can inherit constructors.
- Replace macros with generated source or typed operations. `Embed.text("query.sql")` tracks a UTF-8 file relative to the calling source. `?location:SourceLocation` captures the caller. Pass intrinsics through lambdas.

## Identity, copies and metadata

| Need | Choose | Trap |
|---|---|---|
| Shared identity | class | Ordinary classes cannot implement `Equatable`, `Hashable` or `Comparable`. |
| Structural shape | anonymous record / typedef | Wider records, classes, interfaces and Dynamic view as narrower structures without copying, but opening a hot typedef adds guarded field accesses; keys use identity. |
| Copied data or composite key | `struct` | Nested values copy; referenced objects stay shared. `rows[i].x++` writes back; `var p = rows[i]; p.x++;` edits a copy (watch W1004). |
| Low-level C representation | flat `struct` (`@:flat` / `@:portable`, `@:assertLayout`) | C ABI layout is inferred from fields; use for both copying and `RawPtr<T>` access. Legacy `@:value` / `@:repr("C")` metadata are retired. |

```haxe
struct Cell implements Hashable { public final row:Int; public final col:Int = 0; }
function example():String {
	final a = new Cell(3, col: 1);
	final b = a.with(col: 2);
	final labels:Map<Cell, String> = [a => "start", new Cell(3, 2) => "end"];
	return labels.get(b)?.trim() ?? "missing";
}
```

- **Memberwise:** type stored fields, omit `new`; initializers give defaults. `.with(...)` replaces even finals on the copy, named only **in declaration order**. `value with {field: x}` does it for structs and anonymous structures, in any order; nullable bases need a check first. Don't assume synthesis for annotations or native layouts, including nested narrow fields.
- **Equality:** structs and payload enums opt into `Equatable` for `==`, `Hashable` for value keys (includes equality), `Comparable` for declaration order (fields, or cases then payloads). Nullary enums get all three automatically and cannot override `equals`/`hash`.
  - Components must conform for synthesis. With handwritten `equals(other:T):Bool` also write `hash():Int` for hashing and `compare(other:T):Int` for ordering. `Type.enumEq` bypasses custom equality.
  - `interface K extends Equatable {}` enables equality through the interface. `std.Comparison.sort(items)` sorts in place.
- **Paths:** `(\Rect.origin).then(\Point.x)` or `\Rect.origin.x`. `KeyPath<R,V>` reads via `p.get(root)`; `WritableKeyPath<R,V>` adds `p.set(root, v)` with struct writeback. Stored accessible fields only; nullable only at the leaf.
- **Deltas:** `implements Diffable` for up to 32 stored fields: `haxeon.Diff.mask(before, after)`, `Diff.bit(\Style.width)`, `Diff.apply(target, before, after)` on mutable data. Bits follow declaration order, not wire IDs.
- **Types:** `final t:TypeValue<Int> = Int;` then `t.isInstance(d)` or nullable `t.downcast(d)`. An Int passes a Float test; a whole Float doesn't pass an Int test.
- **Metadata:** declare `@:annotation struct Range { public var min:Float; public var max:Float; }`, apply `@:Range(0.25, 1.0)` to a struct or field; read native descriptors via `typeInfo<T>()` (flat generic instances have their layout too).

## Enums and switches

- Replace parallel tables with `enum Shape { public final sides:Int; Circle(r:Float) {sides: 0}; Square {sides: 4}; }`. Supply constants per case or give defaults. Methods can use `this`; constructors are functions: `final mk:Float -> Shape = Shape.Circle;`.
- **Closed codes:** `enum Format:Int { Rgb = 3; Rgba; }`. Omitted Int codes increment; `:String` defaults to the case name. No payloads. Read `format.rawValue`; `Format.fromRaw(n)` returns null for unknown codes.
- **Bit sets:** `enum abstract Access(Int) implements Flags { var Read = 1; var Write = 2; }` (also Int64). `(Access.Read | Access.Write).contains(Access.Read)`. `insert`/`remove` return new values; `fromRaw` throws a **String** for unknown bits.
- Prefer `shape.match(Circle(_))` for predicates, `switch [a, b]` for tuples, `case {x: n}:` for structure patterns, `case parse(_) => Ok(v):` for extractors. Use `println(value)` or `'$value'` for typed formatting; `Std.string` can expose the underlying code.
- **Exhaust statement switches too:** Bool, enums, raw enums and closed enum abstracts. Include a fallback for flag combinations.
  - Explicitly cover `case null:` at the root. Omitting it can compile: on HL a null enum/raw enum can throw `"Null access"` and a null Bool can match `false`.
  - Nested nullable payloads or tuple positions tested below another pattern require null coverage (E1021); an unconstrained arm can cover it.

## Absence, failure and cleanup

- **Absence:** `Null<T>`. Each manifest defaults to `nullSafety = "strict"`. Use `"warn"` to migrate, `"off"` for legacy code, `"strict-threaded"` to distrust mutable fields even after a check.
- Snapshot mutable fields or captured locals before checking across calls. `if (x is Child)` narrows, numbers too, and keeps the type it had: a `Base` that `is Named` has the members of both and converts to both; `x as? Child` is null for another type, and `case c is Child:` tests and binds in a switch. Prefer them to `cast x`, also written `(cast x : T)`, which checks nothing. `@:pure` calls preserve field refinements. `map.exists(k)` narrows a stable lookup. `list[i] is Child` narrows the element until any array write or call that may make one; over an `await` only locals, and `final` fields of them, that nothing writes stay narrowed. `?.` evaluates once and skips arguments on null.
- **Dynamic:** in strict code, implicit conversion to a type without a natural default warns (W1009) and rejects null at runtime, including structs, enums and enum abstracts. Bare `T` is an error (E1005); read `Null<T>` first. A typed JSON view doesn't validate fields.
- In `"warn"` and `"off"`, nullable scalars can become zero/false (W1001). Prefer `??`; `@:noWarning("null-default")` suppresses only that warning, not null-safety diagnostics. Limit `@:nullSafety(Off)` to the smallest expression possible.
- **Expected failure:** prelude `Result<T,E>`. Prefix `try` extracts Ok or returns Err from the enclosing function **or lambda**. Align errors first; parenthesize nesting: `try (try expr)`.

```haxe
import std.text.ParseError;
enum PortError { BadNumber(cause:ParseError); OutOfRange; }
function port(text:String):Result<Int, PortError> {
	final n = try Int.parse(text).mapErr(PortError.BadNumber);
	return n < 1 || n > 65535 ? Err(OutOfRange) : Ok(n);
}
```

- `Result<Void,E>` uses `Ok()` and `case Ok():`. Chain `.map` or `.andThen`; handle, propagate or explicitly discard (`_ = save();`). `MustUse` catches dropped results even in Void callbacks (E1033).
- **Bugs:** throw `Exception`. Mark never-returning helpers `@:noReturn` so `x ?? fail("missing")` narrows. Inspect `RuntimeError.kind`: `IndexOutOfBounds`, `NullAccess`, `InvalidCast`, `InvalidLength`, `InvalidState`.
- **Scope:** `scoped var` (not `scoped final`) requires `Disposable`. No reassignment, aliasing, storage, return or capture. For `Effect`, `Derived` and `NativeArena` use `defer x.dispose();` instead. For `FileLock` defer `lock.release();`.
  - Both unwind in reverse order on loop exits, propagated Err and exceptions. `defer { ... }` reads locals at exit; snapshot changing bindings. The original exception wins over cleanup failures.
- **Callbacks:** `closureParameters` defaults to the workspace's, else `"escaping"`. In `"borrowed"` packages (including the SDK's) and the stdlib, required non-null callbacks are borrowed. Optional and nullable callbacks can escape.
  - To store, return or capture for later, mark the whole forwarding chain: `function keep(@:escaping cb:() -> Void)` (E1034). Overrides cannot weaken borrowing.

## Collections, numbers and text

- **Typed arrays:** out-of-range reads and writes throw, even `a[a.length] = v`. `Array<Dynamic>` casts retain storage checks. Through `Dynamic`, reads past the end return null; writes still require a valid slot.
  - `reserve(n)` hints capacity only. Grow with `push` or `resize(n, fill)`; class fill aliases one object. Without a natural default even `resize(0)` fails (E1035); shorten with `truncate(n)`.
- **Receivers beat extensions:** `xs.fold(0, (acc, x) -> acc + x)` reverses both orders from `Lambda.fold`. Use `.any`, `.all`, `.find`, `.count`. Array map/filter are eager; `xs.iterator().filter(f).map(g).toArray()` defers until collection. Forward callbacks as `@:escaping`.
- **Built-in `Map`** already supports `Hashable` keys. `for (k => v in map)` walks insertion order, skips removed entries and ignores new keys. Snapshot with `keyArray()`/`valueArray()`.
- **`std.collections`:** choose `HashMap<K:Hashable,V>` for `reserve(expected)`. Its `keys()`/`values()` return arrays directly; no `iterator()`/`keyValueIterator()` or `keyArray()`/`valueArray()`. Use `SortedMap` for key order.
  - Return `ReadonlyArray<T>` or `ReadonlyMap<K, V>` instead of a defensive `copy()`; pass part of an array as `Span<T>` (`Span.of(xs, offset, n)`) or `ReadonlySpan<T>`. None copies or allocates, and all show later writes to the array or map.
  - Maps and `Set` use `size()`. Arrays, `Deque` (`pushBack`/`popFront`), `PriorityQueue` (minimum first) and `SmallArray` use `length`.
- **Numbers:** primitive `Int64` accepts `5000000000`. Managed storage supports `Int8`, `UInt8`, `Int16`, `UInt16`, `UInt32`, `UInt64`, `Float32`. `Int32`/`Float64` alias `Int`/`Float`. Widen first: `UInt8.MAX + 1` wraps.
  - `Int.parse(s, radix)` and `Int64.parse(s, radix)` default to decimal. Like `Float.parse(s)` they return whole-input Results. Check `.isFinite()`. `Float.toInt()` truncates and saturates; `Int64.toInt()` wraps.
  - Use `.clamp`, `.abs`, `.min`, `.max` on all three; `.sqrt()` on Float. `x.floor()` returns Float.
- **String:** `s.trim().lines()`, `.startsWith`, `.replace` need no helpers. Length and legacy indices count UTF-16 units; `.byteLength()` counts UTF-8 bytes. Iterate `.codePoints()` or `.graphemes()`.
  - Null-check `s.find(needle)` and use that TextIndex with `s.slice(s.startIndex(), at)` on the same string. `new std.text.TextCursor(s).advance()` reads a code point. Build with `StringBuilder.append`, `Numbers.fixed(x, 2)`, `Format.hex(n)` in `std.text`.
  - `std.regex.Regex.compile(pattern)` returns a Result; `.matchesWhole(s)` validates. Neither it nor EReg supports lookaround or backreferences.

## Files, processes and services

- In `std.fs` use `Path.of(dir).join(name)`, `Files.readText(path)`, `Files.writeAtomic(path, bytes)`. Confine relative access with a scoped root:

```haxe
import std.fs.FileError;
import std.fs.Path;
import std.fs.Root;

function readUnder(dir:Path, name:Path):Result<String, FileError> {
	scoped var root = try Root.open(dir);
	return root.readText(name);
}
```

- `FileHandle.open(path, Read)`, `Watcher.open()` and `std.net.TcpStream.connectTo(host, port, seconds)` return Results of Disposables. `FileLock.tryAcquire(path)` returns `Ok(null)` when busy.
- `std.io`: call `Stdio.setBinary()` before binary stdio. `Reader.read(b)` returns a Result with count (0 = EOF); `Writer.write(b)` writes all on success.
- `std.process`: `new ArgumentParser("demo", "summary").flag("debug", "Debug").parse(Environment.arguments())`. `new Command(program).args(argv).output(seconds)` bypasses a shell (timeout defaults to -1); even on Ok check `output.succeeded()`.
- `std.random`: `new Random(seed).int(limit)` for repeatability, `SecureRandom.bytes(32)` for secrets. `std.crypto.Sha256.digest(bytes)` returns Bytes. Encode URL components via `std.encoding.Url.encodeComponent(s)`. Log via `new std.log.Logger("demo").info("ok")`.

## Time, tasks and state

- `std.time`: `Instant.now().after(seconds)` for deadlines; persist `Clock.unixTime()`. UTC `DateTime.of(y, m, d)` (months 1–12) and `DateTime.parseIso(s)` return Results; emit `.toIso()`.
- Inject `TimeSource` (`MonotonicTime.shared` or `new ManualTime()` with `.advance(seconds)`). Use `time.now().secondsSince(start)` and `!time.now().isBefore(deadline)`. `Instant.elapsed()` always reads the OS clock.
- `std.async.Promise<T>` exposes `.future`. Complete on the owner's tick; `Promise<Void>` takes `complete()`. No scheduler moves work; `onComplete` can run inline. From `main`, `AsyncLoop.run(async () -> { … })` runs to the end and answers its value, if any; over NativeKit `AsyncRuntime.run(runtime.events, …)`, with `TcpSocket.connect(host, port)`/`read`/`writeAll`, `TcpServer.accept`, `Dns.resolve(host)` and `HttpClient.send` (`exchange` for a streamed body). `HttpServer.onRequestAsync`/`onWebSocket` handlers can `await`; one that throws answers 500 (`std.async.Supervisor`). `onRequest` is for handlers that answer without waiting.
  - An `async` function that throws, before or after an `await`, settles as `Failed(error)`; `await` throws it again, so `try`/`catch` around `await` works. Producers use `promise.fail(e)`. Observe a future in the turn it starts (`await`, `onComplete`, `Future.all`), or its failure is reported to the loop.
  - `future.cancel()` only requests via `promise.setControls(...)`. `promise.cancel()` settles as Cancelled. `future.stopObserving()` settles as Stopped without cancelling work.
- `std.thread.Thread.spawn("index.scan", () -> scan())`; `.join()` returns or rethrows. `Channel<T>` capacity 0 is unbounded. On the owner tick prefer `trySend`/`tryReceive` and handle Results.
  - `Guarded<T>`: `with(fn)` for values, `withVoid(fn)` for mutations, `tryWith(fn)` to avoid blocking, `replace(next)` to swap.
  - Lazy immutable statics: `static final CONFIG = Once<Config>();` read by `CONFIG.get(() -> load())` (`getOrTry` for a `Result`). A throw or `Err` leaves it unmade. Lint `shared-mutable-static` judges `Once<T>` by `T`.
  - Mark callback parameters `@:parallel` to check captures and transitive static access. Snapshot captured maps **before** entering (`keyArray()`/`valueArray()`); walking them inside fails. Write disjoint `out[i]` slots. `@:threadSafe` asserts safety without synchronizing; `spawn` alone doesn't check.
- `std.events.EventEmitter<T>`: expose `.event`, emit synchronously with `.emit(v)`, dispose the connection from `.connect(handler)`.
- `std.reactive`: use `Signal<T>.value`, lazy `Derived` or a class implementing prelude `Observable` (`@:unobservable` for caches). Replace tracked structs whole. Use `ReactiveRuntime.withoutTracking(fn)` for incidental reads.
  - `new Effect(fn)` runs immediately, then at flush after invalidation. Write on the owner outside tracking; call `ReactiveRuntime.flushEffects()` in a custom loop.

## JSON, wire and RPC

- **External JSON:** `std.json.Json.parse(text)` returns `Result<JsonValue,JsonError>` and rejects duplicate keys. `value.field("x")?.asInteger()` yields `Null<Int64>`; also `asNumber()`, `asText()`. `Json.print(value)` writes plain JSON.
- **Typed peers:** in `std.wire`, use `MessagePack` (Bytes) or `JsonWire` (versioned JSON). `MessagePack.encode(item)` and `MessagePack.decode<Item>(bytes)` generate codecs; decode returns `Result<Item,WireError>`. `MessagePackFrame.pack(payload)` frames bytes; `unpack(frame)` returns `Result<Bytes,WireError>`.
  - Use concrete acyclic stored data, not Dynamic or computed properties. `JsonWire` fails on a missing field unless it has a default, is `@:optional` or is `Null<T>`; `MessagePack` gives missing scalars and containers empty values. Validate after decoding: constructors can be bypassed even for finals. On HL both readers can throw `NullAccess` on a present required scalar abstract; decode its underlying scalar, then wrap.
  - For durable schemas run `haxeon lint --fix --pin-wire Item src/Item.hx` per declaration, including nested types. Pin all fields/cases or none; use unique positive IDs. Migrate name keys before renaming. Add nullable/defaulted fields; unknown fields can be skipped, unknown cases fail.

```haxe
@:wire typedef Item = { @:id(1) var title:String; }
interface Titles { @:id(1) function title(request:Item):String; }
```

- **Bundled `haxeon.rpc`:** one required request per method; non-Void response or `Future<Response>`; method IDs all or none. `server.serve<Titles>(impl);` installs routes. Numeric routes: `RpcMethod.wire<Req,Res>(id)` with `register`/`call`.
- `client.of<Titles>().title(item)` returns `Future<Result<String,RpcError>>` (default 1000 ms; override with `of<Titles>(2500)`). Domain Results nest. Handle `Success(Ok(v))`, `Success(Err(e))`, `Failed(e)`, `Cancelled` and `Stopped`; check `e.mayHaveRun()` before retrying.
- `ServiceDispatch.of<Service>(impl)` (`std.rpc.ServiceDispatch`) gives each method's `name`, `doc`, `readOnly`, `inputSchema`, `outputSchema`, `errorSchema` and `invokeJson:JsonValue -> Result<JsonValue, DispatchError>` for JSON callers such as MCP; `@:name`/`@:readOnly` annotate methods. Match `InvalidArgs(message)` (not called; unknown argument names included) and `HandlerError(message, data)`. Methods returning `Future` need `ofAsync`, whose `invokeJson` returns a `Future` of that Result.
  - Long-running methods take a `ProgressReporter` parameter (not in the schema; the dispatcher passes it): `progress.report(current, total, message)`, `progress.step(message)`. In process pass `ProgressReporter(event -> ...)`; by JSON use `invokeWithProgress(input, listener)`, with `ServiceDispatch.progressNotifications(params, send)` as the listener for MCP `notifications/progress`.
- `JsonSchema.of<T>()`/`toJson<T>()` (`std.wire.JsonSchema`) describe what `Json.encode` writes, `/** */` comments included. `@:min`, `@:max`, `@:minLength`, `@:maxLength`, `@:pattern`, `@:minItems`, `@:maxItems` on fields and service parameters add limits; `ServiceDispatch` enforces them, `Json.decode` doesn't. `@:wire(string)` writes a payload-free enum as its case names.
- Test with `MemoryTransport.pair()` and `new RpcConnection(pair.client, time)` plus its server counterpart. Register `onComplete`, then `server.poll(); client.poll();`. Pump both without reentry.
- `RpcClient.poll()` drives handshake and reconnect; `current()` is nullable, requests aren't replayed. For manual `RpcHandshake.client`/`server`, poll until `isFinished()`. Use application codes for error text; reserved `busy` decodes without it.

## Native boundaries

- **Binary:** HL strings can reject NUL. `std.bytes.Bytes.view(b, off, len)` aliases; `b.sub(off, len)` copies. For text use `std.encoding.Base64.encode(b)`. `b.setStruct(off, v)`/`b.getStruct<T>(off)` copy portable fields little-endian; `Bytes.sizeOf<T>()` includes padding that writes leave untouched.
- **Scratch:** one `std.memory.Arena` per thread. `final mark = arena.save(); defer arena.restore(mark); final tmp = arena.alloc<Particle>(n);` for `T:Portable`. `alloc<Int>`, `alloc<Float>` and `allocBytes` give the same `ArenaSlice<T>`; `.asView()` is its `BytesView`. `arena.list<T>(capacity)` is a growing `ArenaList<T>` (a copy is the same list; never grow one made before `save` until the `restore`). `std.text.StringView.ofUtf8(view)`, or `text.view()` of a `String` (no `asView()`), reads UTF-8 in place: `trim`, `slice`, `equalsLiteral`, `parseInt(invalid)`, `parseFloat()`. All, as `bytes.view()`, `MappedFile.view()` and `std.collections.Span`, are `@:borrowedView`: never stored, nor read after the arena's `reset`/`trim`/`dispose`, a write to the `BytesBuffer` or an `await` (E1037). After `restore`, stale views alias later allocations unreported.
- **No-GC hot paths:** mark a function, method or whole type `@:noGc`: E1038 rejects what could allocate on the GC heap and calls of unmarked functions (`docs/design/NO_GC_ISLANDS.md`). Inside, `arena.alloc<T>` is fine, growing included (native targets); so are `Null<Int>`/`Null<Struct>` locals, arguments and results, and methods with defaults (`bytes.view()`, `arena.allocBytes(n, 64)`); `Ok`/`Err`/`Some`/small enum values, `try` on a `Result`, `sum = sum.add(v)` in a loop and `items[i].add(v)` are fine too. Nullable statics, array elements and enum payloads are not. Fail through a `@:noReturn @:noGc` function. A class behind an interface with a struct-returning method keeps its own enums and `Result<Struct, Int>` unboxed. HashLink, wasm32 and wasm-gc builds audit the optimized code and report a struct or enum value left in a box, also as E1038, alike in development and release; `haxeon check` and the editor report the same errors when the project's own code has an island (milliseconds, also with `Result`, overridden methods and interfaces; a build's time once when an island first fails, or when its enum is one other code boxes or keeps in a generic class); live (`--watch`) and `--no-inline` builds are not audited.
- **Pointers** (`runtime.memory`): `final arena = new NativeArena(); defer arena.dispose(); final p:RawPtr<Int32> = arena.alloc(4);`. Alignment ≤16 bytes; no marks. Reset/dispose invalidates all pointers. `offset` counts elements, `byteOffset` bytes.
  - `T:Flat` excludes managed references; `T:Portable` also excludes pointers and ABI-dependent widths. Require layouts with `@:flat`/`@:portable`. Edit flat structs, `Pair<Int, Float>` included, via `p.ref.field`; `load()`/`store(v)` copy.
  - Lend `@:scoped s:Span<Int32>` and read `s.get(i)`. `NativeSpan.borrow(fn)` keeps the owner open; retain via `.toArray()`. On HL use `final out:RawPtr<Int32> = RawPtr.frameBytes(4);` for a C out-parameter: positive literal, no escape or managed pointers.
- **ABI:** on a C-layout class or flat struct (generic instances included) use `sizeof<T>()`, `alignof<T>()`, `offsetof<T>("field")` and typed `.castTo()`. Check two Float32 fields x,y with `@:assertLayout(8, "y", 4)`; a flat struct may hold generic instances, a `@:repr("C")` one may not. If strict initialization (E1005) conflicts with forbidden initializers (E1022), put `@:nullSafety(Off)` on that record alone.
- **Build:** choose `native.hxon` (`target`, optional `file = "native.hxon"`, `staticTargets`; builds directly with Ninja and auto-generates CMake for app runners), `native.sources` with `native.includeDirs` (`native.std` applies to C++ in direct builds), `native.cmake` (`source`, `target`), **or** `native.cargo` (`manifest`, `library`). Omit `library` for `<pkg>.hdll`; name one shared target with `library` or aggregate outputs with `libraries`.
- **Bindings:** list `.hxi` in `ffi.interfaces` and naming maps in `ffi.projections`, or generate with `ffi.imports`. Recipe: `{"name":"geo","header":"../include/geo.h","library":"geo","interface":"Geo"}`. Header and `includes` paths are recipe-relative. C `typedef const char *hxi_utf8;` maps to String.
  - C++: `"language":"c++"` with `select`. `"profile":"direct"` excludes `cxxThunks` and `cxxVirtual`. Opt into `cxxLifetimes` for lifetimes; generated thunks and `projection` require `library`.
  - `haxeon ffi project geo.hxi --calls` shows dispatch. Read `haxeon ffi check geo.hxi` output even on exit 0. Supply dependencies. Both default to `portable-abi64`; use `@target("portable")` in HXI for both widths.
  - Opaque pointer: `@borrowed` or `@owned("release_symbol")` → `Owned<T>`; `defer handle.close();` and pass `handle.borrow()`. Value handle: `handle foo : u32 @destroy("fn");` then bare `@owned`.
- Use `@:hlNative("lib", "symbol")` on static externs for HL natives. For runtime C symbols: `std.ffi.Library.open(path)`, `.resolve(symbol, args, result)` and `.close()`.

## GPU, Canvas and UI

- Implement `haxeon.platform.App`. `Runtime.launch(create)` owns the loop; `Runtime.openApp(create)` for desktop host ticks. Read `runtime.arguments` without `--frames`/`--render-thread`. Register one `runtime.drive(surface, null, poll)`; poll returns maximum wait **seconds**.
- `window.createSurface(haxeon.gpu.SurfaceOptions.forGpu(w, h))`. Create GPU resources in `ready()` while idle; changing them mid-render throws `BindingError`.
- `<sourceRoot>/shaders/Triangle.glsl` → `import shaders.Triangle;`. Generated before typing under `build/<target>/generated/shaders/`; `shaderVariants` generates variant enums.
  - Use sokol-shdc GLSL without `#version`: `@vs`/`@fs` or `@cs`, `@end`, `@program`; share `@block` sections. Separate `texture2D` + `sampler`: `texture(sampler2D(tex, smp), uv)`.
- In `frame` use framebuffer pixels and nonempty `CommandBuffer` instances from this renderer. Gate compute on `renderer.features().compute`:

```haxe
scoped var batch = renderer.batch().computePass().commands(simulate)
    .windowPass(tick.width, tick.height).commands(render).seal();
var step = batch.frameStep();
defer step.dispose();
frame.submit([step]);
```

- **Standalone 2D:** record with `Canvas`, retain via `list.update(canvas)` on `DisplayList.create()`, then `haxeon.canvas.Renderer` → `render(list, surface)` or `frameStep`. Inside UI use `CanvasView`.
- **`haxeon.ui.host`:** `UiHost.run` (on demand), `UiHost.open` (host ticks), `EmbeddedUiHost.attach` (foreign surface).
  - Use a `struct` implementing `haxeon.ui.core.Component` and `Equatable` to skip equal subtrees; `new Keyed(id, child)` for moving siblings. Configure the style struct with `new LayoutStyle { width = LayoutAxis.grow() }`.
- **UI over GPU:** `UiOverlay.attach(window, surface, runtime.events)`; `overlay.invalidate()` on external changes. Bind `uiStep = overlay.frameStep(view, frame, tick)`; submit `[gpuStep, uiStep]` and defer both disposals.
- **GPU in UI:** offscreen `picture = image.graphicsImage()` → `new GraphicsSurfaceViewportContent(GraphicsSurface.fromImage(picture), w, h)` → `new GpuViewport("scene", content)`. Invalidate content and overlay on redraw. Dispose overlay → content.surface → picture → renderer.

## Performance and HL collection

- **Measure churn:** warm up, then subtract `std.memory.Collector.allocatedBytes()` and `.allocations()` readings around the same workload on a quiet process.
  - For sites: `Collector.startCensus(65536)` (bytes per stack sample), `stopCensus()`, `writeCensus(path)`. For survivors: `printLiveCensus(label)` collects and prints.
- **Attribute:** `haxeon run --profile=sampling,alloc` captures a host development console for Perfetto (`.pftrace`). Mark work via `haxeon.ProfileSpan.begin(name)`/`.end(name)`, `ProfileCounter.set(name, n)` and `ProfileFrame.mark()`. Inspect `haxeon hl-stat MODULE --ops --top 20 --dump NAME`.
- **Keep records closed:** build hot typedef records from checked fields. One conversion from Dynamic can open a shape program-wide, adding guarded field accesses.
  - Nullable scalars and eligible `Result<T,E>` can stay unboxed in locals, fields and direct calls. Expect boxing at erased boundaries and in `Array<Null<Int>>`. A Dynamic escape can disqualify an entire enum specialization.
  - Group same-width nullable scalar fields: presence bytes can share padding. On Linux x64/arm64 JIT and release AOT, eligible classes up to five words (40 bytes including header and padding) can use inline bump allocation.
- **Expose fields to optimization:** inline small struct accessors before scalar replacement. A generic struct holds number and struct arguments unboxed (`Pair<Int, Vec2>`), flat when they are; nested and generic structs cross non-inlined calls without a box. `@:generic class` specializes scalar/struct layouts and shares reference layouts; move statics elsewhere (E1007).
  - Put `try`/`catch` in the **caller** of a hot kernel. A handler anywhere in the function can block JIT loop-register optimization and release allocation sinking. Prefix `try` on Result needs no handler.
  - Walk `for (k in map.keys())` directly rather than saving the iterator. `std.collections.SmallArray<T>` holds four items before allocating a backing array. Try local `inline function` or a borrowed lambda into a small helper; measure rather than assuming zero allocation.
- **Collector presets:** `Collector.setMode(Interactive)` requests concurrent marking for latency (32 MiB trigger floor); `Throughput` favors batches (64 MiB), `LowMemory` collects earlier (16 MiB). Check `concurrentMark()` and `lastPauseSeconds()`.
  - Optional Immix VM build `-DHL_GC_LINES=ON` (default OFF): 128-byte lines, opportunistic parallel evacuation. Neither line pages nor `HL_GC_YOUNG=1` support concurrent marking. Young collections turn themselves on where they pay (JIT on Linux and macOS, AOT on Linux x86-64); `HL_GC_YOUNG=0` keeps them off.
  - Separate long-lived class/enum pages from scratch with `@:lifetime(graph)` (eight named groups per program). Between phases `Collector.collectFully()` clears 64 KiB of stale stack and forces full collection; follow with `Collector.trim()` to release free memory.

## Live edits: confirm the running revision

- Host `haxeon run --watch` relaunches unless the entry file exposes all five functions without defines (module functions or static methods on the entry class). The live host skips `main`.
- `start(arguments:String):Void` gets a JSON array as text. Keep `tick():Int` bounded: edits apply between ticks; zero ends the loop. `close():Int` releases resources and returns exit status.
- **Patch:** compatible bodies preserve objects. Field additions can fit the default four reserved slots per class. Give new fields nonthrowing declaration initializers; constructors don't rerun.
  - Optional `liveRelease():Void` → `ui.releaseRetained()`; `liveRebuild():Void` → `host.requestFrame()` even after refusal.
- **Reload:** incompatible field, base, dispatch, enum or global changes can require `saveState():String` → close → start → `restoreState(state:String):Void`. Carry versioned data, not handles or closures.
- **Observe:** tail `<output>.watch-events.jsonl` (`HAXEON_WATCH_EVENTS`); runtime output is in `<output>.watch.log`. Set `HAXEON_WATCH_TIMINGS=1` for timing events.
  - Follow `rebuild-started` → `build-failed` or `build-ok` → `patch-published`. Match the revision to `patch-applied`, `patch-rejected` or the completion `reload` message `reloaded the module at revision N`, not the initial reload notice.
  - `--strict-live` refuses incompatible edits instead of reloading; the compiler can retract up to three recent publications. If `patch-applied` says `lack field values`, the revision **is running** with zero/null fields on old objects. Restart.
- **Restart:** non-Haxe edits can restart the process; `--watch --restart` forces it. Restart the watch itself after compiler changes. Custom host: `haxeon build --compiler-only --patchable` retains patch history; `--live` was removed.

## Reference docs (read on demand)

Paths are relative to the Haxeon root (`haxeon/docs/...` from a parent repo, `docs/...` inside Haxeon):

- **Language & types:** `docs/reference/LANGUAGE_SUPPORT.md`, `STRUCTURAL_EQUALITY.md`, `KEY_PATHS.md`, `SCOPED_CLEANUP.md`, `ERRORS.md`, `docs/learn/null-safety.md`
- **Stdlib:** `docs/reference/COLLECTIONS.md`, `ITERATION.md`, `NUMBERS.md`, `TEXT.md`, `FILES.md`, `IO.md`, `PROCESSES.md`, `NET.md`, `TIME.md`, `DATES.md`, `ASYNC.md`, `THREADS.md`, `JSON.md`, `ENCODING.md`, `RANDOM.md`, `LOGGING.md`
- **Wire, RPC & native:** `docs/reference/MESSAGEPACK.md`, `JSON_WIRE.md`, `RPC.md`, `BYTES.md`, `ARENAS.md`, `NATIVE_MEMORY.md`, `C_HEADER_FFI.md`, `docs/guides/04-calling-c-and-cpp.md`
- **GPU, UI & apps:** `docs/guides/01-first-app.md`, `03-ui-basics.md`, `06-gpu-basics.md`, `docs/reference/WRITING_SHADERS.md`
- **CLI, targets, perf & live:** `docs/reference/MANIFEST.md`, `CLI.md`, `cli/build-run.md`, `cli/packages.md`, `cli/test-quality.md`, `TESTS.md`, `PROFILING.md`, `WASM_BACKEND.md`, `docs/guides/05-shipping.md`, `docs/reference/LIVE_PATCHING.md`, `docs/internals/LIVE_PATCHING.md`, `docs/guides/02-live-editing.md`
