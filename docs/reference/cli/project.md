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
haxeon migrate --workspace materia.workspace.json
```

## clean

`haxeon clean` removes what builds wrote for the project: its `outputDir` (and `outputDir-instrument`, the instrumented
build's) and its tests project's. An alternate manifest (`--project haxeon.checks.toml`) has its own, `build/checks` by default;
cleaning the `haxeon.toml` beside it removes all of `build`, that one included. What projects share stays: the compiler workers, the native CMake cache, the artifact
cache, the package source cache and a workspace's `buildDir`, with the modules of `[[generate]]` items. An `outputDir` that would hold the project itself is refused, never removed.

## doctor

The `doctor` command checks Haxeon's own installation (the compiler, the HashLink runtime), the C and C++ toolchain
that an app, a package with C or C++ code and a build ahead of time need, and the Android SDK tools. It
prints one `ok:` or `missing:` line for each. The toolchain is looked up as the builds find it: on Linux and macOS the
C and C++ compilers (`CC` and `CXX`, else `cc` and `c++`, `gcc` and `g++` or `clang` and `clang++`), on macOS the Xcode
command line tools first, on Windows MSVC through `vswhere` (Visual Studio or its Build Tools with the C++ tools); then
CMake 3.24 or later, Ninja or Make (not on Windows), and on Linux `pkg-config` with the development files of GTK 3,
OpenGL and Fontconfig, which the UI package's window needs. When a tool is missing it prints the command that installs
the toolchain on this system (`apt-get` on Debian and Ubuntu, `dnf` on Fedora, `xcode-select --install` and Homebrew on
macOS, `winget` on Windows). It exits with 1 only when Haxeon's own installation is incomplete: a program builds without
the toolchain.

## setup

`haxeon setup android` installs the Android toolchain that Android builds use: the pinned command-line tools (downloaded
when absent), then the pinned platform-tools, Android platform, build-tools, NDK and CMake. They go into `ANDROID_HOME`
(or `ANDROID_SDK_ROOT`), else into an Android SDK directory inside the Haxeon installation.

## platforms

`haxeon platforms` lists the targets with the backend each builds. See [Targets and backends](build-run.md#targets-and-backends).

## devices

`haxeon devices` reports connected Android devices.
