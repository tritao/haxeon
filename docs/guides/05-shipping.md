# Shipping

This guide turns an app into something you can give to someone else: a desktop executable built ahead of time, an
Android package, and a WebAssembly module. The desktop (Linux, macOS, Windows) is the complete path today; the others are
described as far as they go, with what is not ready yet said plainly.

The [desktop example](examples/05-shipping/my_app/) uses the SDK's runners. The commands below are Linux's;
each desktop section says what differs on macOS and Windows. For the Android and web sections, use the
[first app](01-first-app.md) with its default platform list and platform-specific entry points.

## What each platform has today

| Platform | What you can ship |
| --- | --- |
| Linux | An executable compiled ahead of time, with its libraries in one directory. |
| macOS | An app bundle (`my_app.app`) compiled ahead of time, with its libraries inside it. Not signed or notarized yet. |
| Windows | An `.exe` compiled ahead of time, with its DLLs in one directory. No installer yet. |
| Android | A debug APK. See [Android](../reference/ANDROID.md) for prerequisites. |
| Web | A bundle with a `.wasm` module, the app’s web runner and the SDK loader. |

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

## Desktop: a development build and a release build

A plain `haxeon build` makes a development build: the desktop runner (a CMake project) links the HashLink VM
into an executable, and the compiled program sits beside it as `my_app.hl`, which the VM compiles to machine code as it
loads it. That is what `haxeon run --watch` patches while the app runs.

To ship, build in release mode:

```sh
haxeon build --build-mode=release
```

A release build compiles the program ahead of time. The compiler writes the program as C (`build/host/main.c/`), and
the runner compiles that C with your C toolchain into the executable, with the VM's runtime linked in and no compiler at
run time. Nothing loads a module, so there is no `my_app.hl` beside it. The result is in `build/linux/app/`:

```text
build/linux/app/
  my_app                      the app
  libnativekit.so ...         the native libraries of the packages the app uses, with their symbolic links
  libnativekit_gpu.so ...
  libnativekit_ui.so ...
```

Run it there to check it:

```sh
build/linux/app/my_app
```

or through `haxeon`, which builds first:

```sh
haxeon run --build-mode=release
```

A release build cannot be watched or patched live; `haxeon run --build-mode=release --watch` says so and stops. Go back
to `haxeon run --watch` for development.

On macOS the release build is the bundle `build/macos/app/my_app.app`: the executable in `Contents/MacOS`, the
libraries in `Contents/Frameworks`, and the `Info.plist` made from `[app]`. On Windows `build/windows/app/` holds
`my_app.exe` and the libraries' DLLs; it is built with Visual Studio's C++ compiler (MSVC), and it is a Windows program,
which opens no console window when started from Explorer but prints to the terminal that starts it.

## What to distribute on Linux

Distribute the whole `build/linux/app/` directory. The executable finds its libraries in its own directory, wherever
that is, so the directory can be unpacked anywhere. Keep the symbolic links between the library files, as `tar` does:

```sh
tar -czf my_app-linux-x86_64.tar.gz -C build/linux app
```

On the other machine:

```sh
tar -xzf my_app-linux-x86_64.tar.gz
./app/my_app
```

The executable itself needs only the system's C library. The UI package's libraries use the desktop's own GTK 3, OpenGL
and Fontconfig, which desktop Linux distributions install. The machine that builds the app needs their development
files as well, which `haxeon doctor` checks ([Get started](00-get-started.md) installs them). Build on the
oldest distribution you want to support: a program built against a newer C library than the one on the machine does
not start there.

The executable, the libraries and their versions are your app's: there is no Haxeon installation to ship.

## What to distribute on macOS and Windows

On macOS, distribute `my_app.app`, for example zipped with `ditto -c -k --keepParent build/macos/app/my_app.app
my_app.zip`. The build signs it only as the linker does, so on another Mac it opens after the user allows it in System
Settings; signing it with your Developer ID and notarizing it is not done for you yet. On Windows, distribute the whole
`build/windows/app/` directory: the executable finds its DLLs beside it. The machine that runs it needs the Microsoft
Visual C++ runtime, which most Windows machines have; an installer is not made for you yet.

## Command-line programs

A console project (`haxeon create my_tool --template console`) has no runner. Its release build compiles the program
ahead of time into an executable, with the shared libraries of the packages it uses beside it:

```sh
haxeon build --build-mode=release
```

```text
build/linux/bin/
  my_tool                     the program
  libnativekit.so             the native libraries of the packages it uses, when it uses any
```

The executable finds those libraries in its own directory, so distribute the whole directory: `build/macos/bin/` on
macOS, `build/windows/bin/` (with `my_tool.exe`) on Windows. `haxeon run --build-mode=release -- ARGUMENTS` builds it and
runs it with the arguments. As for an app, the C library on the build machine sets the oldest Linux it runs on.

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

The runner is where packaging that is particular to your app belongs, such as install rules or a desktop entry. The
macOS runner has the bundle's `Info.plist.in`, and the Windows runner the version resource (`app.rc.in`, where an icon
goes) and the manifest (`app.manifest`). The runners use no icon yet: the `icon` of `[app]` is not read by them. A
Windows app is a Windows program; one that wants a console window of its own, such as a server with a log, sets
`WIN32_EXECUTABLE` off in `windows/CMakeLists.txt`, as the comment there shows.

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

For the template counter, eject the web runner once so the compiler reads the page's
[`web/exports.txt`](../reference/WASM_BACKEND.md#executable-targets). Then build and serve the bundle:

```sh
haxeon create . --eject web
haxeon build --target wasm32
python3 -m http.server --directory build/web/wasm32 8000
```

Open `http://localhost:8000/` to test the bundle. Ship that directory to a static web host that serves
`.wasm` files as `application/wasm`. You can also build with `--target wasm-gc` and ship
`build/web/wasm-gc/` for browsers with Wasm GC. The bundle includes the runner's page, `main.wasm`,
`haxeon-host.js` and `haxeon-build.js`. To customize the page, edit `web/index.html` and rebuild.

Apps with native packages also ship a `host/` directory. The SDK can supply a prebuilt host for the
NativeKit, UI and audio targets. If that host is missing or lacks a required native package, the runner
builds a host from source. Install Emscripten and put `emcmake` on `PATH` or set `EMSDK`. The native code
must build for WebAssembly; packages declaring FFI header imports require a native target.

## Checklist

1. Set `name`, `id` and `version` in `[app]`.
2. `haxeon build --build-mode=release`.
3. Run `build/linux/app/my_app` once from a copy of the directory somewhere else.
4. Archive `build/linux/app/` with `tar`.

## Next

- [The build reference](../reference/cli/build-run.md#build): every `haxeon build` option.
- [RELEASES.md](../reference/RELEASES.md): what a Haxeon release archive holds, and what it needs on the machine that
  builds your app.
