# Shipping

This guide turns an app into something you can give to someone else: a desktop executable built ahead of time, an
Android package, and a WebAssembly module. The desktop (Linux, macOS, Windows) is the complete path today; the others are
described as far as they go, with what is not ready yet said plainly.

The [desktop example](examples/05-shipping/my_app/) uses the SDK's runners. The commands below are Linux's;
each desktop section says what differs on macOS and Windows. For the Android and web sections, use the
[first app](01-first-app.md) with its default platform list and platform-specific entry points.

## What each platform has today

| Platform | Output | Current limits |
| --- | --- | --- |
| Linux | `build/linux/app/` (AOT executable + shared libraries) | Needs system GTK 3, OpenGL, and Fontconfig; build on your oldest target glibc. |
| macOS | `build/macos/app/my_app.app` (AOT bundle + `Contents/Frameworks/`) | Linker-signed only; Developer ID signing and notarization are manual. |
| Windows | `build/windows/app/` (`my_app.exe` + DLLs) | Needs the MSVC runtime; no installer generator yet. |
| Android | `build/android/app-debug.apk` | Debug APK; see [Android](../reference/ANDROID.md) for prerequisites. |
| Web | `build/web/<target>/` (`.wasm`, page, loader, optional `host/`) | Requires WebGL2 (and Wasm GC browser support for `wasm-gc`). |

> **Icons:** The runners do not read `[app].icon` yet. Customize platform resources after ejecting the runner if you need an app icon.

## The app's identity

An app is a project with an `[app]` section. Its name, identifier and version are the app's, not the package's, and every
platform's build reads them from here:

```toml
[app]
name = "My App"
id = "com.example.my_app"
version = "1.0.0"
platforms = ["linux", "macos", "windows"]
```

`id` is a reverse-domain name (`--org` of `haxeon create` gives its prefix); it is also the macOS bundle's identifier.
`platforms` enables builds for the listed platforms. [MANIFEST.md](../reference/MANIFEST.md) lists the section's fields.

## Desktop: release builds

`haxeon build` produces a development build (a HashLink VM runner paired with `my_app.hl`) for fast iteration and
`haxeon run --watch`. To ship, build ahead of time in release mode:

```sh
haxeon build --build-mode=release
```

Release builds compile your code to C (`build/host/main.c/`) and link it into a standalone executable with no `.hl`
module beside it. Live patching is disabled in release mode (`haxeon run --build-mode=release --watch` exits with an
error). On Linux, the output lives in `build/linux/app/`:

```text
build/linux/app/
  my_app                      the app
  libnativekit.so ...         the native libraries of the packages the app uses, with their symbolic links
  libnativekit_gpu.so ...
  libnativekit_ui.so ...
```

Run it directly or through `haxeon`:

```sh
build/linux/app/my_app
haxeon run --build-mode=release
```

On macOS, `Info.plist` is generated from `[app]`, the executable lives in `Contents/MacOS`, and libraries sit in
`Contents/Frameworks`. On Windows, MSVC builds a GUI subsystem executable (no console window when launched from Explorer;
terminal output still works when started from a shell).

## Packaging by platform

- **Linux:** Distribute the entire `build/linux/app/` directory. The executable resolves libraries relative to itself,
  and there is no Haxeon installation to ship. Preserve symbolic links with `tar`:

```sh
tar -czf my_app-linux-x86_64.tar.gz -C build/linux app
```

  On the target machine:

```sh
tar -xzf my_app-linux-x86_64.tar.gz
./app/my_app
```

- **macOS:** Distribute `my_app.app`, for example zipped with
  `ditto -c -k --keepParent build/macos/app/my_app.app my_app.zip`.
- **Windows:** Distribute the whole `build/windows/app/` directory so `my_app.exe` finds its DLLs beside it.

## Command-line programs

A console project (`haxeon create my_tool --template console`) has no runner. Its release build writes a standalone
executable and any package shared libraries to `build/<platform>/bin/`:

```sh
haxeon build --build-mode=release
```

```text
build/linux/bin/
  my_tool                     the program
  libnativekit.so             the native libraries of the packages it uses, when it uses any
```

Ship the whole `bin/` directory (`build/macos/bin/` on macOS, `build/windows/bin/` with `my_tool.exe` on Windows). Run
it with `haxeon run --build-mode=release -- ARGUMENTS`.

## The runner is yours

By default the SDK manages the runner under `build/generated/PLATFORM/runner/`. To customize packaging, eject
the runner for that platform and commit the resulting directory, including its hidden runner metadata. On Linux:

```sh
haxeon create . --eject linux
haxeon build --build-mode=release
cmake -S linux -B build/linux-cmake -DCMAKE_BUILD_TYPE=Release
cmake --build build/linux-cmake
```

`haxeon build` now uses `linux/CMakeLists.txt`. It writes `build/generated/linux/haxeon.cmake` with the program
and native packages and builds the runner. An IDE or packaging script can then use the last two commands to rebuild
the runner alone. After an SDK upgrade, `haxeon create . --update-runner --platforms linux` updates unmodified
template files and reports local changes for review.

The runner is where app-specific packaging belongs, such as install rules, a desktop entry, macOS `Info.plist.in`, or
Windows version resources (`app.rc.in`) and `app.manifest`. To open a console window for a Windows app (for example, a
server with logs), set `WIN32_EXECUTABLE` off in `windows/CMakeLists.txt` as noted in its comment.

## Android

An Android build compiles the app and its packages' native libraries, and packages them with Haxeon's Android host, for
`arm64-v8a` and `x86_64`, into a debug APK:

```sh
haxeon build --target android
haxeon run --target android
```

The APK is `build/android/app-debug.apk`. Use `haxeon devices` to list devices and emulators.
Android packaging needs the Android SDK and an installed Haxeon SDK containing `platforms/android/haxeon-host.aar`.
Use the NDK for apps with native packages. `haxeon doctor` reports the toolchain and host paths.

Set the package ID, launcher label and version in `[app]`. To edit the Gradle project, manifest and resources,
run `haxeon create . --eject android` and work in `android/`. For signing or an App Bundle, prepare the inputs with
`haxeon build --target android --gradle-inputs build/generated/android/inputs.properties` and configure those tasks in your Gradle project.
See [Android](../reference/ANDROID.md) for installation and live editing.

## The web

Build and serve the bundle directly—`haxeon build` automatically includes the managed runner's `web/exports.txt`:

```sh
haxeon build --target wasm32
python3 -m http.server --directory build/web/wasm32 8000
```

Open `http://localhost:8000/` to test the bundle. Ship that directory to a static host that serves `.wasm` files as
`application/wasm`, or build with `--target wasm-gc` for browsers with Wasm GC. Each bundle includes the runner page,
`main.wasm`, `haxeon-host.js`, and `haxeon-build.js`.

Run `haxeon create . --eject web` only when customizing `web/index.html` or `web/exports.txt`, or when building with
`--compiler-only`. Apps with native packages also include a `host/` directory; see
[WebAssembly](../reference/WASM_BACKEND.md) for prebuilt hosts and rebuilding a host from source with Emscripten.

## Checklist

1. Set `name`, `id` and `version` in `[app]`.
2. `haxeon build --build-mode=release`.
3. Run `build/linux/app/my_app` once from a copy of the directory somewhere else.
4. Archive `build/linux/app/` with `tar`.

## Next

- [The build reference](../reference/cli/build-run.md#build): every `haxeon build` option.
- [RELEASES.md](../reference/RELEASES.md): what a Haxeon release archive holds, and what it needs on the machine that
  builds your app.
