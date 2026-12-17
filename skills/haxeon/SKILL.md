---
name: haxeon
description: Haxeon — use when writing, reviewing, optimizing, debugging, or migrating Haxeon .hx code; configuring, building, or testing haxeon.json or haxeon.toml projects; or changing HXI bindings, wire/RPC contracts, or live reload.
---

# Haxeon for Haxe 4 developers

**Start at the consuming manifest.** Find its entry, source roots, dependencies, defines, target and package policies. A library, its tests and the app can all have different policies. Use the project's Haxeon SDK and bundled VM, not stock `haxe` or a system `hl`. For shared sources isolate extensions behind `#if haxeon` and exercise both compilers. If versions disagree, check `haxeon --version` and verify against the matching source and regression tests, not a roadmap.

## Write the API the compiler can see

- Prefer module functions for stateless operations, including `function main():Void`. Omit the package line at the root. Use `internal` for types and members shared within a **manifest package**, not a dotted namespace. Grant test packages access via `package.friends`; keep internal types out of public signatures.
- Resolve ambiguous secondary types (E1029) with `import native.Types.Kind;` or `import native.Types as Native;` and `Native.Kind`. The alias is a namespace. Qualify a case as `Kind.Ready` when its name also resolves to a module.
- Give reusable behavior a body on the interface itself; implement competing defaults explicitly. Use `<T:Reference>` for identity semantics. Type parameters need bounds for the operations you use. Fix inference at the declaration (empty arrays/maps, null-only returns, mutually dependent fields) or supply the **callee's own** type arguments: `make<String>()`, `result.map<String>(f)`.
- After a positional prefix, name arguments **in declaration order**, skipping optional/defaulted ones: `area(2, scale: 10)`, or `area(2, scale:)` for local `scale`. Works on declared calls, not arbitrary function values. Parameter names are source API.
- For writable properties after construction use `new Button("Save") { disabled = true, tooltip = "Save file" }`: setters run in written order. A subclass can inherit its base constructor; a root class still needs one.
- Replace macro-generated code with ordinary source, a prebuild generator or the typed operations below. No general macro execution. `Embed.text("query.sql")` takes a literal UTF-8 file path relative to the **calling source** and tracks changes. Add `?location:SourceLocation` to capture the caller automatically. Wrap a compiler intrinsic in a lambda when passing it as a function.

## Choose identity or value semantics

Use a class for shared identity, a typedef record for an exact data shape, a **struct** for copied state, coordinates, options or composite keys. Project a wider record explicitly; a class or a wider structure need not satisfy a narrower structure. Two identical-looking anonymous records are distinct map keys.

```haxe
struct Cell implements Hashable {
	public final row:Int;
	public final col:Int = 0;
}

function example():String {
	final a = new Cell(3, col: 1);
	final b = a.with(col: 2);
	final labels:Map<Cell, String> = [a => "start", new Cell(3, 2) => "end"];
	return labels.get(b)?.trim() ?? "missing";
}
```

- For memberwise construction and named-only `.with(...)`, type every stored field and omit `new`. Initializers supply defaults. An explicit constructor, annotation struct or native layout (including nested narrow fields) changes that rule. `.with` can replace finals on the **copy**.
- Assignment, arguments and array reads copy structs, including nested values, but share referenced objects. `rows[i].x++` writes the slot; `var p = rows[i]; p.x++;` edits a copy. Return and assign back transformed values. Treat W1004 as a lost update.
- For `==` on structs or comparing arbitrary payload enum values, declare `implements Equatable`; for value keys use `implements Hashable`, which includes equality. Synthesis needs conforming components. For class payloads match explicitly or write `equals(other:T):Bool` and, if hashable, a consistent `hash():Int`. `Type.enumEq` bypasses custom equality. `implements Comparable` derives declaration order (fields, or cases then payloads); `std.Comparison.sort(items)` sorts in place.
- Replace string reflection with `final p = (\Rect.origin).then(\Point.x);` or `\Rect.origin.x`. `KeyPath<R,V>` reads via `p.get(root)`; `WritableKeyPath<R,V>` adds `p.set(root, v)` with struct writeback. Accessible stored fields only; nullable only at the leaf. For up to 32 stored fields, `implements Diffable` enables `haxeon.Diff.mask(before, after)`, `Diff.bit(\Style.width)` and `Diff.apply(target, before, after)` on mutable data. Bits follow declaration order, not stable wire IDs.
- For runtime type tokens use `final t:TypeValue<Int> = Int;`, `t.isInstance(d)`, `t.downcast(d)` (nullable). An Int is a Float in a type test; a whole Float isn't an Int. A typed view of dynamic JSON doesn't validate its fields; conversion may fail on read.

## Put behavior on the enum

- Enums can implement interfaces, hold statics and define methods using `this`. Replace parallel tables with per-case constants: `enum Shape { public final sides:Int; Circle(r:Float) {sides: 0}; Square {sides: 4}; }`. Supply each constant on every case or give it a default.
- For closed codes: `enum Format:Int { Rgb = 3; Rgba; }`. Omitted Int codes increment; `:String` uses the case name. No payloads. Read `format.rawValue`, validate with `Format.fromRaw(n)` (null if unknown).
- For combinable bits: `enum abstract Access(Int) implements Flags { var Read = 1; var Write = 2; }` (also Int64). `(Access.Read | Access.Write).contains(Access.Read)`; `insert`/`remove` return new values. Here `fromRaw` **throws** for unknown bits. Include a default for combinations.
- Cover Bool and enum cases even in statement switches. Prefer exhaustive nested patterns like `case Err(BadNumber(Empty)):` so additions break the right callers. Handle nullable subjects explicitly. For typed names and abstract formatting, use `println(value)` or `'$value'`; `Std.string` erases to Dynamic and can print the underlying code.

## Absence, expected failure, bugs

**Absence → `Null<T>`.** Each manifest defaults to `nullSafety = "strict"`. Use `"warn"` to migrate, `"off"` for legacy code, `"strict-threaded"` to distrust mutable fields even after a check. Snapshot a mutable field or captured local **before** checking it across calls or callbacks. `?.` evaluates once and skips arguments on null; use `??` for a deliberate fallback. `map.exists(k)` narrows a stable lookup. Read uncertain Dynamic inputs as nullable first (W1009); in strict code a null converted to a non-null reference throws. In unchecked code nullable scalars can silently become zero/false (W1001).

**Expected failure → prelude `Result<T,E>`.** Return an error enum, not a String exception. Prefix `try` without a catch extracts Ok or returns Err from the enclosing function **or lambda**. Align the error type first:

```haxe
import std.text.ParseError;

enum PortError {
	BadNumber(cause:ParseError);
	OutOfRange;
}

function port(text:String):Result<Int, PortError> {
	final n = try Int.parse(text).mapErr(PortError.BadNumber);
	return n < 1 || n > 65535 ? Err(OutOfRange) : Ok(n);
}
```

- `Result<Void,E>` uses `Ok()` and `case Ok():`. Chain with `.map` or `.andThen`; handle, propagate or explicitly discard (`_ = save();`). `MustUse` catches dropped results even in Void callbacks (E1033). Reserve `.unwrap()` for invariants.
- **Bug → `Exception`.** Mark always-throwing helpers `@:noReturn` so `x ?? fail("missing")` narrows. For runtime checks catch `RuntimeError` and inspect `e.kind` (`IndexOutOfBounds`, `NullAccess`, `InvalidCast`, `InvalidLength`, `InvalidState`), not message text.

## Make lifetime explicit

- Bind a `Disposable` with `scoped var`; it disposes on block exit. Keep the binding local: no reassignment, aliasing, storing, returning or capturing. For other releases use `defer handle.close();` or `defer { ... }`. Both unwind together in reverse order, including loop exits, propagated Err and exceptions. Deferred code reads locals **at exit**; save a final first if the binding can change. An original exception wins over cleanup failures.
- `closureParameters` defaults to `"escaping"` in manifests. In `"borrowed"` packages and the standard library, required non-null callback parameters are borrowed unless marked: `function keep(@:escaping cb:() -> Void)`. Mark the whole forwarding chain if storing, returning or capturing for later (E1034). Optional and nullable callbacks can escape. An override cannot weaken a borrowed contract.

## Prefer the typed standard library

Use receiver methods without `using`; built-ins win over extensions. Import domain modules (`import std.fs.Files;` then `Files.readText(path)`). Keep compatibility APIs where shared code requires them.

- **Typed arrays:** both reads and writes outside `0...length` throw, even `a[a.length] = v`. `reserve(n)` hints capacity only; grow with `push` or `resize(n, fill)`. Class fill aliases one object; use a comprehension for distinct ones. Without a natural default even shrinking via one-argument resize can fail (E1035). Use `truncate(n)` or `truncate(0)`. Casting to `Array<Dynamic>` keeps backing-store type checks. Indexing through `Dynamic` instead returns null past the end; writes still require a valid slot.
- **Loops:** `xs.fold(0, (acc, x) -> acc + x)` reverses **both** orders from `Lambda.fold`. Use `.any`, `.all`, `.find`, `.count` directly. Array map/filter are eager; `xs.iterator().filter(f).map(g)` is lazy. For tight loops prefer direct iteration over intermediate collections.
- **Maps:** on built-in `Map`, `for (k => v in map)` walks in insertion order, skips removed entries and ignores new keys. Use `map.keyArray()`/`valueArray()` for snapshots, `map.size()` for count. In `std.collections`, use `Set<T>` and `HashMap<K,V>` for hashable keys, `Deque<T>` with `pushBack`/`popFront` for queues.
- **Numbers:** primitive `Int64` handles `5000000000` directly. `Int8`, `UInt8`, `Int16`, `UInt16`, `UInt32`, `UInt64`, `Float32` work in managed storage. `Int32` and `Float64` alias `Int` and `Float`. Widen **before** arithmetic: `UInt8.MAX + 1` wraps. Use `Int.parse(s, radix)`, `Int64.parse(s)`, `Float.parse(s)` for whole-input Results rather than prefix parsing; check `.isFinite()` if NaN/infinity are invalid. `x.floor()` returns Float; `.toInt()` truncates and saturates.
- **Text:** `s.trim().lines()`, `.startsWith`, `.replace` need no helpers. Length and legacy indices count UTF-16 units, not UTF-8 bytes (`.byteLength()`). Iterate `.codePoints()` or `.graphemes()`; null-check `s.find(needle)` and use that TextIndex with `s.slice(s.startIndex(), at)` on the same string. `std.regex.Regex.compile(pattern)` returns a Result; `.matchesWhole(s)` validates. The engine, including EReg, rejects lookaround and backreferences.
- **I/O:** use `std.fs.Path.of(dir).join(name)`, `Files.readText(path)`, `Files.writeAtomic(path, bytes)`. For confined relative access open a scoped directory root:

```haxe
import std.fs.FileError;
import std.fs.Path;
import std.fs.Root;

function readUnder(dir:Path, name:Path):Result<String, FileError> {
	scoped var root = try Root.open(dir);
	return root.readText(name);
}
```

Outside Wasm, `new std.process.Command(program).args(argv).output(seconds)` bypasses a shell. Even on Ok check `output.succeeded()`.

## Events, workers and frames

- **Time:** in `std.time`, use `Instant.now()` with `.after(seconds)` or `.elapsed()` for deadlines and durations; persist `Clock.unixTime()` instead. Inject a `TimeSource`: `MonotonicTime.shared` in production, `new ManualTime()` with `.advance(seconds)` in tests.
- **One completion:** `std.async.Promise<T>` exposes `.future`; call `.complete(value)` on its owner's tick. No scheduler moves work for you. `.onComplete` can run inline if already settled. `future.cancel()` only requests cancellation via `promise.setControls(...)`; `promise.cancel()` settles as Cancelled. `future.stopObserving()` settles as Stopped without cancelling work.
- **Workers** (non-Wasm): `std.thread.Thread.spawn("index.scan", () -> scan())`; `.join()` returns or rethrows. Send results to the owner via `std.thread.Channel<T>` (capacity 0 is unbounded); `send`/`receive` can block, use `trySend`/`tryReceive` in a tick and handle Results. Protect shared state with `std.thread.Guarded<T>.with(fn)`. Mark a parallel API's callback parameter `@:parallel` to check captured mutations and transitive static access; read shared inputs and write disjoint `out[i]` slots. `@:threadSafe` asserts safety, not synchronization. `Thread.spawn` alone doesn't enforce that check.
- **Repeated events:** expose a private `std.events.EventEmitter<T>`'s `.event`; `.emit(v)` runs listeners synchronously. Dispose the connection returned by `.connect(handler)`.
- **Derived state:** use `std.reactive.Signal<T>.value`, lazy `Derived`, or a class that `implements Observable` for tracked fields (`@:unobservable` for caches). Replace a tracked struct as a whole. Write on the owner outside tracking, then `ReactiveRuntime.flushEffects()` in a custom loop. `new Effect(fn)` runs immediately, then on invalidation at flush; dispose it when its owner ends.
- **Optional packages:** `haxeon.platform.Runtime.launch(create)` owns the loop; the factory registers one `runtime.drive(surface, null, poll)` and returns an App. Poll returns maximum wait **seconds**. For the UI package use `haxeon.ui.host.UiHost.run(create, options)` or `UiHost.open` for host-driven ticks. Keep stable widget keys across rebuilds.

## Pick a wire contract before encoding

- **External JSON:** `std.json.Json.parse(text)` returns `Result<JsonValue,JsonError>`; `Json.print(value)` writes plain JSON.
- **Typed peers:** import `std.wire.MessagePack` (Bytes) or `std.wire.JsonWire` (versioned JSON envelope). `MessagePack.encode(item)` and `MessagePack.decode<Item>(bytes)` generate codecs from concrete types; decoding returns `Result<Item,WireError>`. Use acyclic stored data, not Dynamic or computed properties. Decoding can bypass constructors even for finals; validate invariants afterwards. On HL, decode required scalar-abstract fields as their underlying scalar (e.g. Float), then wrap: both codecs can throw `NullAccess` even with the field present.
- Names suffice for transient data. For durable schemas run `haxeon lint --fix --pin-wire Item src/Item.hx` per declaration, nested types included. Use unique positive IDs on **all or none** of each type's fields/cases. Preserve IDs; migrate old name-keyed payloads before renaming. Add nullable or defaulted fields for older senders. Unknown fields can be skipped; unknown enum cases fail.

```haxe
@:wire typedef Item = {
	@:id(1) var title:String;
}

interface Titles {
	@:id(1) function title(request:Item):String;
}
```

- **RPC is bundled** (`haxeon.rpc`). Prefer a service interface: one required wire request per method, non-Void response or `Future<Response>`, method IDs all or none. `server.serve<Titles>(impl);` installs routes. `client.of<Titles>(1000).title(item)` returns `Future<Result<String,RpcError>>` (positive timeout in **milliseconds**). A domain Result nests inside the call Result. For existing numeric routes use `RpcMethod.wire<Req,Res>(id)` with `register`/`call`.
- Pump **both** connections without reentering `poll()`. Test with `MemoryTransport.pair()`, `new RpcConnection(pair.client, time)` and its server counterpart. Register `.onComplete` before `server.poll(); client.poll();`. Handle `Success(Ok(v))`, `Success(Err(e))`, `Cancelled`, `Stopped`. Check `e.mayHaveRun()` before retrying side effects. Use application-specific remote codes for text; reserved codes like `busy` decode to textless cases.

## Native boundary and scratch storage

- **Bytes, not strings**, for binary data: HL text conversion can reject embedded NUL. Use `std.bytes.Bytes.view(b, off, len)` to alias, `b.sub(off, len)` to copy, `std.encoding.Base64.encode(b)` for text. For portable flat layouts, `b.setStruct(off, v)` and `b.getStruct<T>(off)` copy little-endian fields. `Bytes.sizeOf<T>()` includes padding; writes leave padding untouched.
- **Scratch:** reuse one `std.memory.Arena` per thread. Within a block: `final mark = arena.save(); defer arena.restore(mark); final tmp = arena.alloc<Particle>(n);` for `T:Portable`. Initialize reused storage. Stale views can alias later allocations after restore/reset.
- **C/C++:** prefer HXI over hand-coded ABI strings. In the manifest choose `native.sources` with `native.includeDirs` (`native.std` applies to C++ in direct builds) **or** `native.cmake` with `source`, `target`, and `library` for a shared library.
- **Bindings:** list `.hxi` files in `ffi.interfaces` and naming maps in `ffi.projections`, or generate via `ffi.imports` on native targets. A minimal recipe: `{"name":"geo","header":"../include/geo.h","library":"geo","interface":"Geo"}`. Header and `includes` paths are relative to the **recipe**. For C++ use `"language":"c++"` and `select` supported declarations; isolate unsupported APIs behind a C shim.
- **Audit bindings:** run `haxeon ffi project geo.hxi` (add `--calls` for dispatch); supply dependent interfaces too. `haxeon ffi check geo.hxi` reports direct-call violations even with status 0. Declare pointer ownership in HXI (`@borrowed` or `@owned("release_symbol")`); for projected owned handles `defer handle.close();` and pass `handle.borrow()`. Use `@:hlNative("lib", "symbol")` on a static extern for an actual HL native. For runtime-loaded C symbols outside Wasm use `std.ffi.Library.open(path)`, `.resolve(symbol, args, result)` and `.close()`.
- **Raw memory** (`runtime.memory`): `final arena = new NativeArena(); defer arena.dispose(); final p:RawPtr<Int32> = arena.alloc(4);`. `p.offset(i)` counts elements; `.byteOffset(n)` counts bytes. For Flat structs use `p.ref.field` in place, `.load()`/`.store(v)` for copies. `@:flat` checks absence of managed references; `@:portable` also excludes pointers and ABI-dependent widths.
- **ABI:** for address-only `@:value @:repr("C") class` records, use `sizeof<T>()`, `alignof<T>()`, `offsetof<T>("field")` and typed `.castTo()` for field pointers. For two Float32 fields x and y, add `@:assertLayout(8, "y", 4)`. If strict initialization requires defaults (E1005) that native fields forbid (E1022), put `@:nullSafety(Off)` on this record alone and initialize the memory before reading.
- **Schema metadata:** declare `@:annotation struct Range { public var min:Float; public var max:Float; }`, apply `@:Range(0.25, 1.0)` to a struct or field and inspect native descriptors via `typeInfo<T>()`.
- Lend a checked range as `@:scoped s:Span<Int32>` and read `s.get(i)`; `NativeSpan.borrow(fn)` keeps its owner open for the callback. Copy with `.toArray()` to retain elements. Raw pointers escape these checks; reset/dispose invalidates **all** native arena pointers.

## Project, targets and verification

- Keep **one** manifest. `haxeon create demo -t console` writes TOML; `haxeon.json` uses the same keys. Preserve existing format. `haxeon migrate --dry-run` previews; actual migration removes JSON. Minimal program: `{"entry":"Main"}` with `src/Main.hx`; libraries omit `entry`. `sourceRoots` defaults to `["src"]`. Scoped dependency roots prefix the package name; for a conventional multi-package tree use `"scopeSourceRoots": false` or list exceptions in `unscopedSourceRoots`.
- `dependencies` paths are manifest-relative and names must match the package. Use `{"path":"../core"}`, `git` + `rev`, a registry range, or cached pure-Haxe `haxelib` + exact `version`. `haxeon install` writes `haxeon.lock`; `install --locked` verifies; `update` deliberately re-resolves. An `app` section selects SDK-managed runners; use `haxeon create . --eject windows` only to customize one.
- **Host** development uses the HL JIT. Full `haxeon build --build-mode release` on desktop compiles C ahead of time; test that artifact separately. `#if hl` includes `hlc`. Android uses HL. For browsers build `--target wasm32` or `--target wasm-gc`, not JS. Both define `wasm`; the latter defines `wasmgc`. Wasm files are in memory; guard unavailable imports and calls with `#if`, restrict declarations with `@:only(hl)`. Filter dependencies with `platforms` too: unsupported native providers can fail **before** typing.
- **Verify every changed module through a consumer.** Run from its project or pass `--project DIR`. `haxeon check -W error` catches warnings but can miss modules the entry doesn't reach. Match production `--target` and `--define`; then build/run the affected path. `haxeon probe.hx` accepts top-level statements but doesn't reproduce all manifest policies. Use `haxeon fmt --check FILE` and `haxeon lint FILE` on edited sources.
- `haxeon test` runs the separate `tests/` project. Without its own entry, it discovers module-level `@:test function decimal():Void Expect.equal(Int.parse("09").unwrap(), 9);` after `import std.test.Expect;` (actual first). Filter with `haxeon test -- --filter decimal`. Wasm tests use Node without native libraries.
- **Investigate cost:** `haxeon build --timings` measures builds. `haxeon run --profile=sampling,alloc` profiles a host development console, not app runners. Measure deltas of `std.memory.Collector.allocatedBytes()` on quiet HL runs, not heap size. Compare `haxeon test --no-inline` for optimizer-sensitive failures.

## Live edits: patch, reload or restart?

Host `haxeon run --watch` relaunches unless it finds **all five** functions in the entry file (module functions or static methods on the entry class, visible without defines). The live host calls these instead of main:

- `start(arguments:String):Void` receives a JSON array as text. `tick():Int` returns 0 to end. `close():Int` releases resources and gives exit status. Keep each tick bounded; edits apply between ticks.
- **Patch:** compatible bodies keep objects and state. An added field can fit layout reserve; give it a nonthrowing declaration initializer. Old constructors don't rerun. A throwing initializer can leave an already published revision with zero/null fields. Optional `liveRelease():Void` drops retained callbacks/UI that could block a patch; `liveRebuild():Void` rebuilds and requests a frame even after refusal.
- **Reload:** plan for changed field types, inheritance, dispatch, enums or global layout. Order: `saveState():String` → close → start → `restoreState(state:String):Void`. Carry versioned data, not handles, closures or object identity. Use `--strict-live` with watch to expose refusals instead of falling back.
- **Restart:** Non-Haxe changes can restart the process. `--watch --restart` forces a fresh process. Restart the watch session itself after compiler changes. Distinguish publication from application in `<output>.watch-events.jsonl`: look for `patch-applied` or `reload`, not just `patch-published`, and exercise preserved state.
- **Custom hosts:** use `haxeon build --compiler-only --patchable` to retain patch history across builds. Replace the removed `--live` with this or `run --watch`, depending on who owns the process.
