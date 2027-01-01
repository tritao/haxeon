# One SDK layout for releases and checkouts

Status: agreed (2026-11-23). Steps 1 (out/sdk staged, one SDK lookup), 2 (runners use `find_package(Haxeon)` and a data-only
fragment) and 3 (the launcher finds its SDK from its own path, the VM is published in `out/sdk/bin`, a release is its SDK,
and Haxeon's home is the SDK everywhere) are built, with release builds through the runner; 4 (packages and the `haxeon` registry) is built, and a release's app template
builds and runs from the archive (`scripts/smoke-test-release.hx`); 5 (a release is the install plus an archive) is built; 6 stages the Android host with an Android toolchain and stages the web loader on all hosts. Reviewed independently before adoption; the five changes from
that review are folded in below.

## Problem

A release and a checkout lay Haxeon out differently, and code branches on which one it is:

- A release has `bin/`, `stdlib/`, `templates/` and `haxeon-release.txt` (`src/tools/dev/ReleasePackage.hx`); a checkout has
  `out/cmake/release/hashlink-runtime/`, `out/cmake/release/hlc-sdk/` and `scripts/haxeon`.
- The launcher (`native/haxeon_main.c`) has compiled-in checkout paths and a release mode; `Sdk.isRelease` and
  `HashLinkPath` branch on the layout; the hlc SDK is found by three separate lookups (`src/tools/AppRunner.hx`,
  `src/tools/dev/AotBuild.hx`, `src/compiler/backend/c/HlcBuild.hx`).
- The release layout is defined twice: in `ReleasePackage` and in the `haxeon-hlc-sdk` CMake target.
- A release is assembled apart from what developers run, so a feature can work in a checkout and break in a release. Today
  `haxeon create` apps build only in a checkout, and the app template writes the absolute path of the checkout's
  `packages/ui` into the user's manifest.

Every new piece an app needs (the runner's SDK, packages, templates, the Android host, a web loader) would add another
release-or-checkout branch.

## Decision

**One SDK layout.** A checkout's native build installs into `out/sdk` with the layout a release ships, and a release is an
archive of it. Haxeon's home is always an SDK root, found from the executable (`bin/..`), as Go and Zig find theirs.

```
<sdk>/
  haxeon-sdk.toml          the manifest: version, target, and where the roots below are
  bin/                     haxeon, hl, haxeon-cli-aot, haxeon-aot, and the CLI and compiler bytecode they run
  lib/<target>/            libhl (JIT), libhl-aot, libhl-debug, libhaxeon-app, libhaxeon-stack, libffi
  include/                 the runtime headers
  cmake/                   HaxeonConfig.cmake and HaxeonConfigVersion.cmake: find_package(Haxeon); HaxeonTarget.cmake: the target triple
  src/                     haxeon_app.c, hlc_main.c, hlc_stack.c
  share/debug/             the gdb, lldb and Visual Studio scripts that print Haxe values (tools/debug/README.md)
  stdlib/  templates/  registry/
  platforms/<target>/      the Android host, the web loader, as their runners land
```

Libraries are per target from the start (`lib/linux-x86_64-gnu/`, later `lib/android-arm64/`, ...): a release is per host,
but an app targets other platforms too. `HaxeonConfig.cmake` selects by the triple that `HaxeonTarget.cmake` resolves from the
system, the architecture (`CMAKE_OSX_ARCHITECTURES`, MSVC's, `ANDROID_ABI`) and the ABI.

**The CLI alone is built ahead of time too.** `bin/haxeon-cli-aot` (`.exe` on Windows, with its `.pdb` beside it under
MSVC) is `cli.Cli` compiled to C and built for size (`-Os`), about 8 MB on Linux against `haxeon-aot`'s tens. The native
build makes it (`HAXEON_CLI_AOT`, on unless cross-compiling), and a release archive carries it. The `haxeon` launcher runs
it before `haxeon-aot` while it is no older than `bin/haxeon-cli.hl`; `HAXEON_CLI_AOT=0` passes it by. In a checkout an
edit to the CLI rebuilds the bytecode only, so the bytecode runs until the next native build; `haxeon dev package` refuses
such a stale one and dates the release's copy after the bytecode's, which an unpacking that keeps modification times
preserves. One that does not keep them may leave it the older, and the CLI then starts the slower way.

**SDK root and source root are different things.** Much of what code reads from home today exists only in a checkout:
`.tools/`, `src/`, `tests/`, `bootstrap/compiler.hl`, `vendor/hashlink`, `native/android/`. The manifest has an optional
`source = "<checkout>"`; `haxeon dev`, the pinned-Haxe rebuild of the compiler and the stale-compiler check ask whether there
is a source root, one capability check instead of layout branches.

**Built files are installed; source trees are named, not copied.** Copies of `stdlib/`, `templates/` and packages in
`out/sdk` would go stale after an edit, send go-to-definition to the copies and make `run --watch` watch the wrong
files. The manifest names those roots: relative to the SDK in a release, the checkout's own directories in a checkout. The
code path is the same; only the manifest differs.

**Runners consume the SDK as a CMake package.** A runner's `CMakeLists.txt` includes the generated fragment, then
`find_package(Haxeon <version> REQUIRED)` and `haxeon_add_app(...)`. The fragment is data only: the app's fields, its
module, the native packages' directories and targets, and a `Haxeon_DIR` hint; adding the packages to the graph is an SDK
function. The package's version file replaces the unchecked `HAXEON_RUNNER_VERSION`, and `AppRunner` reconfigures when the
SDK it configured with changes.

## Packages and the registry

- First-party packages stay in this repository, versioned in lockstep with Haxeon (`PackageCompatibility.CURRENT_HAXEON`),
  so a typer or standard-library change and the packages it affects land together. The registry boundary keeps a later
  split possible.
- The `haxeon` registry is part of the SDK: in a release, an unpacked index and its packages (`registry/index.json`,
  `registry/<name>/<version>/`); in a checkout, a generated index whose entries resolve to `packages/<name>` live, so edits to
  packages show on the next build and live patching keeps working. The resolver consults the SDK's registry first, a network
  index later, under the same name.
- **Lockfile:** a release SDK writes and verifies checksums. A checkout SDK accepts any `haxeon`-registry lock entry whose
  version is in range, verifies nothing and never rewrites it, so a project's lockfile is the same whichever is used. After
  an upgrade whose locked version is absent, resolution picks again within the range, unless `--locked`.
- **Overrides:** a Cargo-style `[patch.haxeon]` (in the project or the user's settings) points a package at a local
  directory without editing dependency lines. A clone's `out/sdk/bin` on `PATH` is the toolchain, as `rustup toolchain
  link` makes one.
- **Publishing** gives packages versions, names them as projects write them (`ui`, `platform`, ...), rewrites path
  dependencies between them to version ranges, includes only what builds (submodules materialized, vendored code trimmed),
  and adds a `nativekit` package wrapping NativeKit, which the others depend on in place of their `../../vendor/nativekit`
  fallbacks. The NativeKit settings `AppRunner` writes today (`NK_BUILD_*`) move into that package.
- Projects state `compatibility.haxeon`; `haxeon create` writes it with `ui = "^0.3"` and no path.

## Risks

- **A prebuilt `libhaxeon-app` against the user's toolchain:** MSVC runtime flavor, the glibc baseline of the build
  machine, LTO objects. Build it on an old baseline without LTO, and keep the option of compiling the VM from the SDK's
  sources in the app's graph.
- **Publishing in place:** `out/sdk/bin` becomes what running sessions execute, so it keeps the staging-then-rename publish
  (`cmake/haxeon-publish.cmake`).
- **Checkout-only tools:** Ninja and ccache are looked up under the `.tools` of the SDK's `source` when it has one
  (`NativeCMakeProvider.ninjaExecutable`, `NativeCompilerCache.executable`); a release finds them on `PATH`, or could ship them.

## Alternatives not taken

- **The SDK is a git checkout (Flutter):** a clone needs the pinned Haxe bootstrap and a native build, and users would not
  run the tested artifact. Kept from it: the tool rebuilds itself when invoked (`scripts/haxeon`).
- **A toolchain manager (rustup):** premature; `compatibility.haxeon` and a linked toolchain on `PATH` are enough until
  several installed versions matter.
- **Packages in their own repositories:** loses atomic compiler and package changes, for no present gain.

## Migration

The VM's directory is fixed, `out/sdk/bin` in a checkout and `bin` in a release: `scripts/hashlink-path.sh` and
`build.HashLinkPath` give it (the path table that chose it per preset is gone), and the tools pass `HAXEON_SDK` alone.

1. **Stage `out/sdk`, moving no paths.** Install rules and a target that stage `lib`, `include`, `cmake/HaxeonConfig.cmake`,
   `src` and the manifest, superseding `hlc-sdk`; one `Sdk.root(home)` replaces the three hlc SDK lookups; the
   release copies the staged SDK; `scripts/smoke-test-release.hx` creates, builds and runs the app template from the archive.
2. **Runner:** `find_package(Haxeon)`, the data-only fragment, the version check, reconfigure on an SDK change.
3. **Launcher and home:** the launcher finds its SDK from its own path and reads the manifest with its `source` field; the
   path table moves to `out/sdk/bin`, `hashlink-runtime` goes, and a release's root is its SDK, whose manifest replaces
   `haxeon-release.txt` (a release is an SDK without `source`). Announced to the other sessions: each worktree rebuilds
   once. The VM's static archives (`libhl.a`, the profiler hooks) are in `lib/<target>`; `HAXEON_HASHLINK_DIR` and
   `HL_GC_TEST_LIBRARY_DIR` are gone. The launcher sets `HAXEON_SDK` alone: Haxeon's home is the SDK, everywhere.
   `project.Sdk` is the one place that knows the layout: the manifest's `source` (`requireSource` for what needs a
   checkout: `haxeon dev`, the pinned Haxe, the compiler's sources, the live host), its `[roots]` (`stdlib`,
   `templates`, `registryRoot`), and the SDK's own directories (`cmakeDirectory`, `includeDirectory`). The compiler, the
   language server and the typed lint rules are given the standard library (`--stdlib=PATH`) instead of finding `stdlib` in
   the working directory. Programs with native C sources compile against the SDK's `include/`, and the scripts CMake
   packages' builds include (`haxeon-native.cmake`, `haxeon-locked.cmake`, ...) are in its `cmake/`. A release writes
   nothing into its directory: the shared native trees a checkout keeps in `out/native-cache` are in the user's cache.
4. **Packages:** versions, the `nativekit` package, publishing with rewritten dependencies, the SDK registry (generated in
   a checkout, unpacked in a release), the lockfile rule and `[patch.haxeon]`; the template uses `ui = "^0.3"`. Built as:
   - a package is published under its directory's name in `packages/` at Haxeon's version; its manifest's `publish` says what
     is left out (`exclude`), what outside directory is copied in (`vendor`, how `nativekit` carries NativeKit), or `false`
     to keep it out;
   - CMake writes the checkout's index at configure time (`out/sdk/registry/index.json`, live `path` entries), and
     `haxeon dev package` publishes those packages into the release's `registry/`, then resolves each from it as a check;
   - a live package is resolved with the manifest publishing would write (`RegistryPublisher.publishedManifest`), so a
     project's graph and lockfile are the same in a checkout and a release;
   - `Sdk.registryRoot(home)` is the one lookup; the `haxeon` registry is the SDK's for the packages it has, the
     source cache's for others;
   - NativeKit is built once, by the `nativekit` package (core and GPU module); the packages built on it (`ui`, `audio`,
     `credentials`, `filesystem`) depend on it and use what it gives (`packages/nativekit/cmake/NativeKitPackage.cmake`):
     its targets, its sources (the UI package reads NativeKit's private headers) and `nativekit_add_module`, which builds
     one NativeKit module as the binding package's library without configuring NativeKit again. In an app's graph that is
     the `nativekit` package's directory, added first. Programs that are not apps build each package in its own tree of the
     shared native cache: a tree's configure waits for the trees of the packages it builds on and finds them with
     `find_package(NativeKitPackage)` through `CMAKE_PREFIX_PATH` (`NativeCMakeProvider`), a tree is named by those trees
     too (`NativeCache`), and its published libraries find theirs in the sibling package directories. A program using
     native packages from a release's registry builds them in the shared native cache under the user's cache, with the
     SDK's `cmake/` scripts (step 3); `scripts/smoke-test-release.hx` builds one with `nativekit` and one with `filesystem`.
5. **Release:** `haxeon dev package` becomes the install, the named roots materialized, and an archive; CI runs the template
   tests against the archive. Built as:
   - the install is a copy of the checkout's `out/sdk` as CMake staged it, without its manifest and live registry, so the
     layout has one definition and a program the native build adds to `bin` (the profiler's recorder, Windows' import
     library) ships without a second list;
   - what only a release has: the programs a checkout builds from the compiler's sources when a command needs them,
     prebuilt and stamped with the sources' digest, which `AotCompiler.shipped` finds beside the VM: the compiler's bytecode,
     whose roles include the tools that carry the compiler (`haxeon lsp`, the typed lint rules, `haxeon ffi`), and the live
     development host in both flavors. So a release does everything a user does, live patching included; `haxeon dev`,
     `--self-hosted` and `haxeon heap inspect` stay with a checkout;
   - the release workflow smoke-tests each platform's archive (`scripts/smoke-test-release.hx`), the app template where it
     has a runner for the platform, and a program and the app patched under `run --watch`.
6. **Other targets:** `platforms/android` (the host AAR, per-ABI libraries) and `platforms/web` (`haxeon-host.js` and the
   prebuilt native host, `host/`) as their runners land; a
   network registry after that.

Release builds through the runner (`PROJECT_BUILDS.md`, step 2) are built, on the SDK's `Haxeon::aot` target.
