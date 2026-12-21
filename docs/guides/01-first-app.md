# Your first app

In this guide you create an app, run it, change it, and build an executable you can give to someone
else, on Linux, macOS or Windows. [Other platforms](#other-platforms) says where Android and the web stand.

## Before you start

[Get started](00-get-started.md) installs the C and C++ toolchain an app needs and Haxeon from a release archive. When
`haxeon doctor` reports nothing missing, you are ready:

```sh
haxeon doctor
```

## Create an app

```sh
haxeon create my_app
cd my_app
```

The app template starts with a counter that runs in a desktop window and in a browser. `haxeon create` prints what it
created and what to run next. It enables Android, Linux, macOS, web and Windows in the manifest. Use
`--platforms linux,windows`, for example, to choose a subset at creation.

## What is in the project

```text
my_app/
  haxeon.toml        the project's manifest
  src/Main.hx        the app's code
  shaders/Quad.glsl  an example shader
```

`haxeon.toml` says what the project is and what it uses:

```toml
version = 1
entry = "Main"
sourceRoots = ["src"]

[package]
name = "my_app"

[app]
name = "My App"
id = "com.example.my_app"
version = "1.0.0"
platforms = ["android", "linux", "macos", "web", "windows"]

[dependencies]
ui = { registry = "haxeon", version = "^0.3", platforms = ["linux", "macos", "web", "windows"] }

[compatibility]
haxeon = "^0.3"

[lint]
preset = "all"
disable = ["prefer-final"]
```

- `entry` is the class whose `main` starts the program, and `sourceRoots` the directories that hold the code.
- Null safety is strict unless the manifest says otherwise (`nullSafety`): the compiler rejects code that could use a
  `null` where a value is required.
- The `[app]` section makes the project an app rather than a command-line program: its display name, its identifier
  (`--org` on `haxeon create` sets the part before the name), its version and the platforms it is built for.
- The desktop and web runners use the SDK’s UI package. The same `UiApplication` receives a `UiHostContext` on both,
  and `UiHost.run(create, options())` selects the host.

[The manifest reference](../reference/MANIFEST.md) describes every field.

The SDK supplies the **runner** that packages your app on each platform. On Linux, for example, the build puts a
CMake project in `build/generated/linux/runner/`. You only need a `linux/` directory beside your code if you
[customize the runner](05-shipping.md#the-runner-is-yours).

## Run it

```sh
haxeon run
```

The first build takes a few minutes: it compiles the UI package's C and C++ code into your app. Later builds compile
only what changed. A window opens with a button and a count of clicks. Close the window to stop the app.

## Change the UI

Open `src/Main.hx`. The `App` class draws the window: its `view` function returns what the window shows, built from
widgets such as `Column`, `Text` and `Button`. Give the window a title and a second button that sets the count back to
zero:

```haxe
function view():View {
	var style = LayoutStyle {
		padding = Insets(24, 24, 24, 24),
		childGap = 12
	};
	return Column([
		Keyed("title", Text("My first app")),
		Keyed("count", Text('You clicked ${Main.count.value} times')),
		Keyed("button", Button("Click me", null, () -> Main.count.value = Main.count.value + 1)),
		Keyed("reset", Button("Reset", null, () -> Main.count.value = 0))
	], style);
}
```

Each `Keyed` gives a widget a key that stays the same from one frame to the next, so the UI knows which widget is
which when it draws the window again. The count is a `Signal` in the `Main` class: setting its `value` draws the window
again with the new count.

Run the app again with `haxeon run` to see the change. To see changes without restarting the app, and without losing
the count, run it with `haxeon run --watch` instead: [Live editing](02-live-editing.md) shows how.

## Build it for shipping

`haxeon run` builds a development version: your code is compiled to bytecode that the Haxeon runtime runs, so it can be
changed while it runs. To build the version you give to people, compile it ahead of time:

```sh
haxeon build --build-mode=release
haxeon run --build-mode=release
```

A release build compiles your code to C and builds it with your C compiler into one executable, in `build/linux/app/`
on Linux with the libraries it uses beside it: ship that directory. On macOS the app is the bundle
`build/macos/app/my_app.app`, and on Windows `build/windows/app/` holds `my_app.exe` and its DLLs. A release build cannot
be edited while it runs; for that, go back to `haxeon run --watch`. [Shipping](05-shipping.md) says what to give people on each
platform.

## Other platforms

- **Linux, macOS and Windows** build and run apps, each through its runner, as above. Console programs
  (`haxeon create my_tool --template console`) build and run there too.
- **Android** uses a Gradle runner. The template's Android entry point prints a greeting instead of opening the counter.
  Use `haxeon build --target android` to make a debug APK, or
  `haxeon run --target android --watch` to edit live on a connected device. See [Android](../reference/ANDROID.md).
- **The web:** for this counter, run `haxeon create . --eject web` once so the compiler sees
  [the page's export list](../reference/WASM_BACKEND.md#executable-targets). Then run
  `haxeon build --target wasm32` or `haxeon build --target wasm-gc` to make a bundle.
  Serve `build/web/wasm32/` (or `build/web/wasm-gc/`) over HTTP and open its `index.html` in a browser with WebGL2.
  The page runs the same counter in `src/Main.hx` using the WebGL2 host and fonts from the SDK.
  Edit `web/index.html` to customize the page and rebuild to see changes.
  See [WebAssembly](../reference/WASM_BACKEND.md) for the two targets.
- **iOS** is planned.

## Next

- [Live editing](02-live-editing.md): change the app while it runs.
- [The CLI reference](../reference/CLI.md): every `haxeon` command.
