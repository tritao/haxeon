# Packages

## add

Dependencies can be added and installed reproducibly. `haxeon add NAME` adds the latest release of `NAME` that is not
yanked from the `haxeon` registry, written as its version range alone (`ui = "^0.3.1"`); `--version RANGE` picks the
range and `--registry NAME` another registry, written as `{ registry = NAME, version = RANGE }`:

```sh
haxeon add ui
haxeon add ui --version "^0.3"
haxeon add widgets --registry local
haxeon add --git https://github.com/example/foo.git --rev main foo
```

## install

`install` records the requested source and resolved Git commit in
`haxeon.lock`; `install --locked` rejects manifest changes and checks out the
exact recorded revision.

Registry sources use the same lockfile path. A registry index records immutable
release checksums, SemVer versions, yanked status, compatibility metadata, and
native provider metadata.

`install --locked` is strict: a locked registry version that is gone is an error, where a build or `install` picks again within the range.

```sh
haxeon install
haxeon install --locked
```

Manifest fields (`[package]`, `[dependencies]`, `[native]`, `[compatibility]`, `[publish]`) are documented in
[MANIFEST.md](../MANIFEST.md). Below are the key dependency workflows.

### Local path dependencies

Host builds resolve local path dependencies declared by package name. A
dependency can provide Haxe sources and optional C or C++ sources; native sources are
compiled into the HashLink native library requested by the build:

```toml
version = 1
entry = "Main"
sourceRoots = ["src"]
target = "host"
outputDir = "build"

[package]
name = "my-app"

[dependencies]
foo = { path = "../foo" }
```

The `foo` package can list native inputs in its own manifest:

```toml
version = 1
sourceRoots = ["src"]

[package]
name = "foo"

[native]
sources = ["native/foo.cpp"]
includeDirs = ["native/include"]
std = "c++20"
```

The direct native build passes `native.std` only for C++ sources, not for `.c` files.
The app runner's CMake helper applies a `c++` standard to C++ sources and, outside
MSVC, a C standard to C sources. This is separate from `std` in an FFI recipe, which
controls Clang's header import and generated thunk compilation. CMake-backed
packages continue to declare their language standard in `CMakeLists.txt`.

Native packages may instead delegate an existing CMake project as one coarse
provider:

```toml
[native]
cmake = { source = "native", target = "foo" }
```

Native providers advertise their supported targets with `native.targets`; the
default source and CMake providers support `host` and `android`. If a generated
manifest says `supportedTargets`, rename that key to `targets` under `[native]`
and list only the providers you supply. The parser ignores `supportedTargets`.
If a package has no provider for a requested target, planning stops with the package and
missing-provider chain—for example, `foo cannot be built for wasm32`—before
compilation or linking begins. A web app is different: the SDK host or a host built by the web runner provides
its natives. Header import recipes still require a native target; use pre-generated HXI interfaces on Wasm.

Packages can also gate resolution with compatibility metadata:

```toml
[compatibility]
haxeon = ">=0.3"
targets = ["host", "android"]
runtimeAbi = "2"
```

These requirements are checked while resolving the package graph, before any
compiler or native action is planned.

### Haxelib

Haxelib is an adapter, not Haxeon's package model. A pure-Haxe Haxelib release
can be placed in the dedicated `~/.haxeon/cache/sources/haxelib/<name>/<version>`
cache (or supplied as an archive under its downloads cache); its `haxelib.json`
is translated to a normal Haxeon manifest. Haxeon does not read global
`haxelib dev` state or execute `extraParams`, macros, or HXML compiler settings;
unsupported settings fail with an explicit import diagnostic.

## update

Re-resolves dependency references (Git refs and compatible registry version ranges) and rewrites `haxeon.lock`.

```sh
haxeon update [--project PATH]
```

## tree

Prints the resolved package dependency graph for the project.

```sh
haxeon tree [--project PATH]
```

## why

Explains which dependency path(s) pull `PACKAGE` into the project's resolved graph.

```sh
haxeon why PACKAGE [--project PATH]
```

## publish

Writes an immutable release and index below `~/.haxeon/cache/sources/registry` for local development. Projects then
reference it as `core = { registry = "local", version = "^1.0" }` (or `core = "^1.0"` for the `haxeon` registry — see
[MANIFEST.md](../MANIFEST.md#the-haxeon-registry)).

`publish` converts path dependencies on packages in the same registry into version ranges, rejects other path
dependencies, and copies Git-tracked files (including submodules) or, outside Git, every file except `publish.exclude`.

```sh
haxeon publish --registry NAME --version VERSION [--project PATH]
```

## package

### check

Validates the resolved package graph (manifest settings, dependency edges, target providers and compatibility rules)
without building artifacts.

```sh
haxeon package check [--project PATH]
```
