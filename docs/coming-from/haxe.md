# Coming from Haxe, HashLink and Lime

Haxeon is an independent language and runtime built on Haxe. It compiles a growing subset of Haxe and is independent
of the Haxe Foundation. You can often move plain `.hx` modules unchanged. Check dependencies and output targets before
you move a whole app.

## Will your source compile?

Start with the [compatibility table](../reference/LANGUAGE_SUPPORT.md#compatibility-at-a-glance) and
[Not yet supported](../reference/LANGUAGE_SUPPORT.md#not-yet-supported). The standard library is a subset too.
Check uses of `sys` and platform-specific imports even if your program uses familiar language features.

Keep Haxe's null-safe access operator: `name?.toUpperCase() ?? "anonymous"` works under strict null safety,
the default for a Haxeon manifest. Legacy Haxe/Haxelib packages can opt out with `nullSafety = "off"` while
porting, with runtime checks enforced at boundaries into strict code. The [null safety example](../learn/null-safety.md)
shows how an early return narrows a nullable value.

`Std.string` is an ordinary function of a `Dynamic`, so `Std.string(price)` of an abstract with its own `toString` prints
the underlying value, where Haxe calls the `toString`. Interpolation knows the type: write `'$price'` or `println(price)`.

Arrays, strings and iterators have more methods than in Haxe, and a type's own method comes before a `using` extension of
the same name. With `using Lambda`, `values.fold(combine, initial)` fails to type, because an array's own `fold` takes
`(initial, combine)`. Write `Lambda.fold(values, combine, initial)` to keep the Haxe callback order, or
`values.fold(initial, (acc, item) -> combine(item, acc))`. The array method passes the accumulator first.

Guard both bounds before reading an array: `i >= 0 && i < a.length ? a[i] : null`. An out-of-range read or
write throws, even a write at `a.length`. Append with `push`. For elements without a natural default, such as
`String`, grow with `resize(length, fill)` and shrink with `truncate(length)`.

Haxeon keeps Haxe's `new Type(...)` and `(get, set)` property syntax for compatibility, and adds shorter idiomatic forms:
- **Optional `new` and field punning:** omit `new` when constructing a type — `Point(1, 2)`, `Map<String, Int>()`, or an
  object initializer such as `LayoutStyle { childGap = 12 }`. When a local or parameter matches the field name, write
  `LayoutStyle { width, height }` instead of `LayoutStyle { width = width, height = height }`.
- **Constructor parameter properties:** prefix constructor parameters with `var` or `final` (and optional visibility) to
  declare and assign fields in one place — `public function new(public final id:Int, final title:String)`.
- **Pattern `is` conditions:** test a single enum variant and bind its payload without a single-arm `switch` —
  `if (result is Ok(value))`.
- **`escaping` parameter modifier:** mark callbacks that outlive a call with `escaping` (`function listen(escaping cb:() -> Void)`)
  instead of `@:escaping`.
- **Modern properties:** write `public private(set) var count:Int = 0;` instead of `(default, null)`,
  `public var length:Int { get return items.length; }` for computed getters,
  `public var value:T { get return stored; set(v) { stored = v; } }` for read-write accessors, and
  `public var width:Float = 0 { get; set(v) { width = v < 0 ? 0 : v; } }` for a backing-field property with a custom
  setter. See [Classes, interfaces and structures](../learn/types.md).
- **Postfix `?` error propagation:** propagate `Result<T, E>` errors with `expr?` (alongside prefix `try expr`), and
  migrate boilerplate propagation switches with `haxeon lint --only result-try --fix`. See [Errors as values](../learn/errors.md).
- **Inclusive ranges and numeric literals:** iterate inclusive ranges with `1..=3`, write binary literals (`0b1010_0110`)
  and `_` digit separators (`1_000_000`), and call methods directly on `Float32`. See [Values and functions](../learn/basics.md)
  and [Iteration](../learn/iteration.md).
- **Numeric generic constraints and unboxed generic structs:** constrain type parameters with `Numeric`, `Signed`,
  `Integer`, or `Floating` and specialize structs such as `Vec2<T:Numeric>` without boxing. See [Structs and value equality](../learn/value-types.md).
- **Read-only reflection with `Mirror`:** inspect values safely via `std.reflect.Mirror.of(v)` returning `MirrorKind`
  and `MirrorField` entries with `Null<Any>` values instead of untyped `Reflect`. See [Runtime inspection with Mirror](../learn/reflection.md).

## Macros and generated code

| Haxe feature | Haxeon |
|---|---|
| Expression macros | Unsupported. Move the behavior into ordinary code or generate the source before the build. |
| Build and auto-build macros | Unsupported. Supply the fields or methods the build would have generated as ordinary source. |
| Initialization macros | The CLI translates `--macro nullSafety(...)` into checker settings; it does not execute macros. An omitted mode or `Loose` means `Strict`. Use `nullSafety` in a manifest. |
| `haxe.macro` APIs | Haxeon has no macro execution environment. If you keep a Haxe generation step, compile its output as ordinary `.hx` and check it against the supported subset. |

[Haxe command lines](../reference/cli/build-run.md#filehxml) · [Null safety](../reference/MANIFEST.md#null-safety)

## Build and dependency translation

| In Haxe, HashLink or Lime | In Haxeon |
|---|---|
| `.hxml`, `-cp src`, `-main Main` | Run `haxeon build.hxml` for supported flags, or put the source roots and entry in `haxeon.toml`. |
| `-D NAME[=VALUE]` and `#if NAME` | Keep `-D` in the Haxe-style CLI, or use manifest `defines` or `--define` in project commands. Check each branch for APIs available on its target. |
| `-lib NAME:VERSION` | Use the exact version from Haxeon's Haxelib source cache. In a manifest use a dependency entry with `haxelib` and `version`. |
| `haxelib dev`, a Git checkout or an unversioned `-lib` | Declare a Haxeon path, workspace or Git dependency with a revision. The global Haxelib installation is outside Haxeon's dependency resolution. |
| Lime XML or HXP, `lime test`, `openfl test` | Create a Haxeon project with its own runners. Translate dependency and build configuration, and port the window, lifecycle and assets to the APIs you choose. |
| `--js` and browser or Node APIs | Build a compatible program with `haxeon build --target wasm32` and supply a Wasm host. Port imports of `js.*` and any DOM integration. |
| `--cpp` and hxcpp | Desktop app release runners build native executables from generated C. Port `cpp.*` code and hxcpp bindings. Use the [C and C++ interop guide](../guides/04-calling-c-and-cpp.md) for headers Haxeon can import. |
| `--hl FILE.hl` and `hl FILE.hl` | Keep those steps with `haxeon` as the compiler and its bundled `hl` as the runner, or use `haxeon run` for the project. |

Place a pure-Haxe release in `~/.haxeon/cache/sources/haxelib/<name>/<version>` or put its archive in the downloads cache.
Haxeon translates its `haxelib.json` to a manifest. The adapter needs exact versions for dependencies. Package settings
such as `extraParams`, macros and HXML compiler settings require manual translation. The CLI documents the supported
flags and the cache layout. [CLI reference](../reference/CLI.md) · [Manifest reference](../reference/MANIFEST.md#settings)

## Libraries and frameworks by output

The checks below used Haxeon at `017a8f078` on Linux x86-64 and Node for Wasm32. A tested row covers the
operation named in its scope. Wasm GC is untested here.

| Library or framework | Host JIT | Native AOT | Wasm32 | Scope |
|---|---|---|---|---|
| `utest.Dispatcher`, upstream `2.0.0-alpha` at `a055e05e` | Tested | Tested | Tested | Add one `Int` handler and dispatch 7. This covers the dispatcher module. |
| Lime and OpenFL | Untested | Untested | Untested | Port or verify the Lime platform layer and runner before testing OpenFL content. |
| HaxeFlixel | Untested | Untested | Untested | Its OpenFL and Lime dependencies need to work on your chosen output. |
| Heaps with HashLink or HTML5 | Untested | Untested | Untested | Verify the renderer, shader tooling and native dependencies for your backend. |
| HaxeUI with OpenFL, HTML or another backend | Untested | Untested | Untested | Verify `haxeui-core` and the selected backend together. |

The existing framework build commands and target-specific outputs remain part of their own toolchains.
[OpenFL targets](https://www.openfl.org/learn/haxelib/docs/targets/) · [Lime docs](https://lime.openfl.org/docs/home/) · [HaxeFlixel installation](https://haxeflixel.com/documentation/install-haxeflixel/) · [Heaps installation](https://heaps.io/documentation/installation.html) · [HaxeUI backends](https://www.haxeui.org/api/guides/backends.html)

## What changes at runtime?

Haxeon's VM is a HashLink fork. The host still runs `.hl` bytecode in a JIT, and Haxeon supports typed
`@:hlNative` bindings. Use the bundled VM for Haxeon builds and verify the library and native signatures your program
loads. The fork adds support for live patches. A compatible patch retains existing objects and state. A module reload
recreates module state, with app state carried over through `saveState` and `restoreState` when the app provides them.
An edit to the native runner or a compiler upgrade requires restarting the corresponding session.
[HashLink bindings](../reference/LANGUAGE_SUPPORT.md#source-declared-hashlink-bindings) · [Live editing](../guides/02-live-editing.md) · [Live patching](../reference/LIVE_PATCHING.md)

Desktop app and console releases build native executables. A standalone Wasm module needs an engine and a host for its
imports. A web app bundles the page and loader; native imports use a compatible SDK host or one built by the web
runner with Emscripten. [Build targets](../reference/cli/build-run.md#targets-and-backends) · [Shipping](../guides/05-shipping.md) · [WebAssembly](../reference/WASM_BACKEND.md)

## Move a small program

Open the [example project](examples/haxe/) and run the commands from its directory. The program formats a duration.
It has no external dependencies or macros. Its only host call is `Sys.println`. The checked-in `build.hxml` sets
the class path and entry, enables the `verbose` define and builds `original.hl`.

With stock Haxe 4.3.7 and HashLink, run the original project.

```sh
haxe build.hxml
hl original.hl
```

Move `src/Duration.hx` first. The conversion is pure arithmetic and needs no port.

```haxe
class Duration {
	public static function toMilliseconds(seconds:Int):Int {
		return seconds * 1000;
	}
}
```

Keep `Main.main` as the entry. Its call to `Sys.println` is available on the outputs used below.

```haxe
class Main {
	static function main():Void {
		final milliseconds = Duration.toMilliseconds(3);
		#if verbose
		Sys.println("Duration:");
		#end
		Sys.println('$milliseconds ms');
	}
}
```

If you start with a JavaScript HXML instead, the first error comes from the target flag. For example, run
`haxeon -cp src -main Main -D verbose --js main.js`:

```text
  --js main.js: Haxeon generates HashLink (--hl FILE) only
```

For the existing HashLink HXML, `haxeon build.hxml` is enough to compile the program with Haxeon. To use project
commands, put the same entry, source root and define in `haxeon.toml`.

```toml
entry = "Main"
sourceRoots = ["src"]
defines = ["verbose"]
compat = ["haxe"]
```

Check the program in the JIT.

```sh
haxeon build
haxeon run --quiet
```

Build Wasm32 and run it in Node. The example's `run-wasm.cjs` provides the module's print import and calls its
exported `main`.

```sh
haxeon build --target wasm32
node run-wasm.cjs
```

A release build compiles the program ahead of time into a native executable, which needs a C toolchain and CMake
(`haxeon doctor` checks for them). It is written to `build/<os>/bin/`, here on Linux:

```sh
haxeon build --build-mode release
./build/linux/bin/haxe
```

On macOS run `build/macos/bin/haxe`, and on Windows `build\windows\bin\haxe.exe`.

Each run prints the same two lines.

```text title="Output"
Duration:
3000 ms
```
