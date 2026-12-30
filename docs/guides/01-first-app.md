# Your first app

In this guide you create an app, run it, change it, and build a standalone release executable on Linux, macOS, or
Windows. [Other platforms](#other-platforms) covers Android and the web.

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

`haxeon.toml` defines the project. The keys you need first are:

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

# ...
```

- `entry` names the entry module or class whose `main` starts the program (module-level `function main()` is supported
  too), and `sourceRoots` lists the source directories.
- Null safety is strict by default (`nullSafety`): the compiler rejects code that could pass `null` where a value is
  required.
- `[app]` marks the project as an app rather than a CLI program: its display name, identifier (`--org` on `haxeon create`
  sets the prefix), version, and target platforms.
- The generated file also includes `[compatibility]` and `[lint]` defaults. The desktop and web runners use the SDK's
  UI package; the same `UiApplication` runs under `UiHost.run(create, options())` on both.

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
		Keyed("button", Button("Click me", onClick: () -> Main.count.value = Main.count.value + 1)),
		Keyed("reset", Button("Reset", onClick: () -> Main.count.value = 0))
	], style);
}
```

Each `Keyed` gives a widget a key that stays the same from one frame to the next, so the UI knows which widget is
which when it draws the window again. The count is a `Signal` in the `Main` class: setting its `value` draws the window
again with the new count.

Run the app again with `haxeon run` to see the change. To see changes without restarting the app, and without losing
the count, run it with `haxeon run --watch` instead: [Live editing](02-live-editing.md) shows how.

## Build it for shipping

`haxeon run` builds a development bytecode module that the Haxeon runtime executes and can patch live. To distribute
the app, compile it ahead of time:

```sh
haxeon build --build-mode=release
haxeon run --build-mode=release
```

A release build compiles your code to C and produces a native executable: `build/linux/app/` on Linux (ship the whole
directory with its shared libraries), `build/macos/app/my_app.app` on macOS, or `build/windows/app/` on Windows
(`my_app.exe` and its DLLs). Release builds cannot be live-edited; use `haxeon run --watch` during development. See
[Shipping](05-shipping.md) for packaging details on each platform.

## Other platforms

- **Linux, macOS and Windows** build and run apps, each through its runner, as above. Console programs
  (`haxeon create my_tool --template console`) build and run there too.
- **Android** uses a Gradle runner. The template's Android entry point prints a greeting instead of opening the counter.
  Use `haxeon build --target android` to make a debug APK, or
  `haxeon run --target android --watch` to edit live on a connected device. See [Android](../reference/ANDROID.md).
- **The web:** run `haxeon build --target wasm32` or `haxeon build --target wasm-gc` to make a bundle. The build
  automatically includes the template's `web/exports.txt` from the managed runner. Serve `build/web/wasm32/` (or
  `build/web/wasm-gc/`) over HTTP and open `index.html` in a browser with WebGL2. Run `haxeon create . --eject web`
  only if you want to customize `web/index.html` or `web/exports.txt`, or when building with `--compiler-only`.
  See [WebAssembly](../reference/WASM_BACKEND.md) for the two targets.
- **iOS** is planned.

## Next

- [Live editing](02-live-editing.md): change the app while it runs.
- [The CLI reference](../reference/CLI.md): every `haxeon` command.
