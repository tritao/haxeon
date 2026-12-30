# Project

## create

`haxeon create DIRECTORY` uses the SDK's `app` template by default: a desktop and web counter using the UI
package, and a greeting on Android. Use `--template console` (or `-t console`) for a console program without an
`[app]` section, or `package` or `native-package` for a library. In an existing directory, plain `haxeon create .`
adds missing template files and keeps existing ones.

For a new app, `--org` sets the identifier prefix (default `com.example`). `--platforms` takes a comma-separated
list, defaulting to `android,linux,macos,web,windows`. For an existing app, edit [`[app].platforms`](../MANIFEST.md)
in the manifest instead.

```sh
haxeon create my_app
haxeon create my_tool --template console
haxeon create .
haxeon create mobile_app --platforms android
```

The SDK manages platform runners under `build/generated/PLATFORM/runner/` at build time. To customize an
existing app's runner, copy it into the project with `--eject` (one or more comma-separated platforms, or
all enabled platforms if omitted). Commit the platform directory including `.haxeon-runner-version` and
`.haxeon-runner-manifest`.

```sh
haxeon create . --eject linux,web
haxeon create . --update-runner --platforms linux
```

`--update-runner` adds missing template files, updates unchanged ones and preserves local edits for review.
Without `--platforms` it updates the app's ejected runners. SDK-managed runners need no update command.

## migrate

`haxeon migrate` rewrites a project's `haxeon.json` (or a variant such as `haxeon.<variant>.json`) or a workspace's
`*.workspace.json` as the matching `.toml` file. It checks that the TOML reads back to the same settings, then removes
the JSON file. `haxeon migrate --dry-run` prints the TOML instead and changes nothing; `--project PATH` names a project
manifest or its directory, and `--workspace PATH` names a workspace file or its directory. Without either flag, `migrate`
looks for `haxeon.json` in the current directory and falls back to a `*.workspace.json` file there.

```sh
haxeon migrate --dry-run
haxeon migrate
haxeon migrate --project app/haxeon.live.json
haxeon migrate --workspace app.workspace.json
```

## clean

`haxeon clean` removes what builds wrote for the project: its `outputDir` (and `outputDir-instrument`, the instrumented
build's) and its tests project's. An alternate manifest (`--project haxeon.checks.toml`) has its own, `build/checks` by default;
cleaning the `haxeon.toml` beside it removes all of `build`, that one included. What projects share stays: the compiler workers, the native CMake cache, the artifact
cache, the package source cache and a workspace's `buildDir`, with the modules of `[[generate]]` items. An `outputDir` that would hold the project itself is refused, never removed.

## doctor

`haxeon doctor` checks Haxeon's own installation, the native C/C++ toolchain, and Android tools, printing one `ok:` or
`missing:` line per check.

- **Haxeon installation:** compiler and HashLink runtime (missing items cause exit status 1).
- **C and C++ compilers:** `CC`/`CXX`, falling back to `cc`/`c++`, `gcc`/`g++` or `clang`/`clang++` on Linux and macOS
  (Xcode command line tools first on macOS), and MSVC with C++ tools via `vswhere` on Windows.
- **Build tools:** CMake 3.24 or later, plus Ninja or Make on Linux and macOS.
- **Linux desktop libraries:** `pkg-config` with GTK 3, OpenGL and Fontconfig development headers for the UI window host.
- **Android SDK tools:** reported when present or missing.

When a tool is missing, `doctor` prints the install command for the current system (`apt-get` on Debian/Ubuntu, `dnf`
on Fedora, `xcode-select --install` and Homebrew on macOS, `winget` on Windows). It exits with 1 only when Haxeon's own
installation is incomplete; pure Haxe programs build without the native toolchain.

## setup

Installs an optional target toolchain:

- `haxeon setup android` — downloads the pinned Android command-line tools (if absent) and installs platform-tools,
  Android platform, build-tools, NDK and CMake into `ANDROID_HOME` (or `ANDROID_SDK_ROOT`), or else into the Haxeon
  installation's Android SDK directory.
- `haxeon setup zig` — downloads the pinned Zig C/C++ toolchain (`zig cc` / `zig c++`) with SHA-256 verification into
  `HAXEON_ZIG_HOME` (or the Haxeon installation's Zig directory) and creates CMake wrappers.

## platforms

`haxeon platforms` lists every target this CLI builds for together with the backend each target selects (`hl`, `hlc`,
`wasm32` or `wasm-gc`), highlighting the current machine's host target. See
[Targets and backends](build-run.md#targets-and-backends).

## devices

`haxeon devices` queries connected Android devices via `adb` and prints their serial numbers and states. Pass a serial
to `haxeon run --target android --device SERIAL` when more than one device is attached.
