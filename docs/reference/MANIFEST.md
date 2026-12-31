# Project manifest

A Haxeon project is the directory holding its manifest: `haxeon.toml`, which `haxeon create` writes, or `haxeon.json`, the
original format, which every command still reads. Both hold the same settings under the same names, so one schema describes
them: a TOML table is a JSON object, a TOML array a JSON array. A directory with both files is a usage error (exit status 2)
that names both; nothing says which one is the project.

`haxeon migrate` turns a project's `haxeon.json` into the `haxeon.toml` that says the same, checks that it reads back to the
same values, and removes the JSON file; `haxeon migrate --dry-run` prints the TOML and changes nothing. `haxeon.lock` stays as
it is, written by `haxeon install` and `haxeon update`.

## The TOML shape

Top-level settings come first, then a section (a `[table]`) for each group. Inside `[dependencies]`, each dependency is an
inline table, one per line:

```toml
version = 1
entry = "Main"
sourceRoots = ["src"]
target = "host"
defines = ["my_define"]
outputDir = "build"

[package]
name = "my-app"

[dependencies]
ui = "^0.3"
foo = { path = "../foo" }
widgets = { git = "https://example.org/widgets.git", rev = "v1.2.0" }
core = { registry = "local", version = "^1.0" }

[format]
indent = "spaces"
indentWidth = 2
lineWidth = 100

```

The same project in JSON:

```json
{
  "version": 1,
  "package": { "name": "my-app" },
  "entry": "Main",
  "sourceRoots": ["src"],
  "target": "host",
  "defines": ["my_define"],
  "outputDir": "build",
  "dependencies": {
    "foo": { "path": "../foo" },
    "ui": { "git": "https://example.org/ui.git", "rev": "v1.2.0" },
    "core": { "registry": "local", "version": "^1.0" }
  },
  "format": { "indent": "spaces", "indentWidth": 2, "lineWidth": 100 }
}
```

A nested group is a dotted section or an inline table, whichever reads better; both mean the same:

```toml
[native]
sources = ["native/foo.c"]
includeDirs = ["native/include"]

[instrument]
minCallMicros = 1
haxe = { include = ["app.*"], exclude = ["app.debug.*"] }
boundary = { imports = "blocking", extra = ["kernel32.dll!Sleep"] }
```

To build C/C++ with a declarative `native.hxon` file (compiled directly with Ninja, and auto-exported to CMake for app
runners), use `[native.hxon]` (or `hxon = { target = "...", library = "..." }` under `[native]`) with `target`, optional
`file` (`"native.hxon"` by default), `inputs`, `library`/`libraries`, and `staticTargets`.
To delegate to CMake, replace the entire `[native]` example with `[native.cmake]` and its `source` and `target` keys.
To build a Rust `cdylib` crate with Cargo, use `[native.cargo]` (or `cargo = { manifest = "...", library = "..." }` under
`[native]`) with `manifest` and `library`, plus optional `package`, `features`, and `inputs`.
The loader rejects a package that combines `native.sources`, `native.hxon`, `native.cmake`, and `native.cargo`.

TOML has no null. Where a JSON manifest writes `null` (`"entry": null`), the TOML one leaves the key out, which means the
same. Comments (`# ...`) are TOML's own; `haxeon add` keeps them when it adds a dependency.

## Settings

Paths are relative to the manifest's directory.

In a workspace, `${workspace}/PATH` names a path below the directory of the nearest enclosing `*.workspace.toml`, so a package
can reach another without counting `../`. A directory that anyone may write to and only a file's owner may delete from
(`/tmp`, `/var/tmp`) is never searched for a workspace file. `${workspace}` works in `sourceRoots`, `unscopedSourceRoots`, `sources`, the `native`, `ffi` and
`generate` paths, and only as a path's first directory. Dependencies take their source from the workspace instead:

```toml
name = "meshkit"                       # short for [package] with a name alone
dependencies = ["geokit", "unitkit"]   # each as the workspace's file declares or finds it
```

`dependencies = [...]` is short for a `[dependencies]` table with `NAME = { workspace = true }` for each name. In a table that
also has other sources, `NAME = "workspace"` says the same.

The workspace file's own settings are described with the commands that read them: `[[projects]]` and `[defaults]` with
[`haxeon workspace`](cli/build-run.md#workspace), as are `members` and `exclude`, `[layering]` (including `[layering.forbid]` and
`[layering.forbid-transitive]`) and `[lint]` (`exclude`, `excludeFiles`, `[lint.excludeFilesByRule]`,
`[lint.allowUnusedDependencies]`, `[lint.allowUndeclaredDependencies]`, `[lint.deny]`, `[lint.allow]`) with
[`haxeon lint`](cli/test-quality.md#lint).

| Key | Type | Default | Meaning |
|---|---|---|---|
| `version` | integer | `1` | The manifest format; only 1 exists. |
| `package.name` | string | the directory's name | The package's name, which dependencies use. A workspace can enforce kebab-case package names (`[a-z][a-z0-9-]*`, no dots, underscores, or consecutive hyphens) with `[lint.deny] kebab-case-package-names = true` alongside `overlapping-source-roots` and `redundant-package-dirs` ([`haxeon lint`](cli/test-quality.md#lint)). |
| `name` | string | | Short for `package.name`, which must then be left out. |
| `package.version` | string | | The package's version; publishing writes it. |
| `package.documentation` | `"required"` | not required | Every public declaration of the package's own modules has a doc comment, its own or one it inherits from the member it overrides or implements; `haxeon check` and `haxeon doc` of the package report each one without as E1032. Packages that depend on it are not checked for it. |
| `package.friends` | array of strings | `[]` | Packages that may use this package's `internal` declarations as its own code does, such as its tests built as a project of their own. Only the package can name its friends. |
| `entry` | string | none | The entry module of a program; a library has none. |
| `sourceRoots` | array of strings | `["src"]` | Source directories. |
| `scopeSourceRoots` | boolean | `true` | Scope the roots to the package: their files belong to it (ownership, `friends`, private access), and a file may declare the package without its directories (`package pkg;` in `X.hx` is `pkg.X`). A module's name follows its package declaration: a file that declares no package is `X`, as in Haxe. The root project's roots are scoped only when its entry is the package or starts with the package name and a dot. Set false for a conventional multi-package source tree. |
| `rootPackage` | string | none | Dotted Haxe package prefix for this package's source roots (for example `"haxeon.ui"`), letting `src/layout/Box.hx` declare `package haxeon.ui.layout;` without nesting directories under `src/haxeon/ui/`. Applies to all roots not listed in `unscopedSourceRoots`, for both the root project and dependencies, overriding `scopeSourceRoots`. |
| `unscopedSourceRoots` | array of strings | `[]` | Roots (listed in `sourceRoots`) that may hold any package. |
| `sources` | array of strings | `[]` | Compile exactly these files instead of every file under the roots. The roots then only say where imports are found: a check or a build of the package, or of one that depends on it, types these files and what they import, and nothing else there. |
| `workspace` | array of strings | `[]` | Member package directories ([Workspace](cli/build-run.md#workspace)). |
| `target` | string | the workspace's `[defaults]` `target`, else `"host"` | `host`, `android`, `wasm32`, `wasm-gc` or `OS-ARCH`. |
| `defines` | array of strings | `[]` | Conditional compilation defines, `NAME` or `NAME=VALUE`. |
| `inline` | boolean | inlining on | `false` builds with `--no-inline`. |
| `nullSafety` | string | `"strict"` | `"strict"`, `"strict-threaded"`, or `"off"`: the null-safety checker's mode for this package (below). |
| `closureParameters` | string | the workspace's `[defaults]` `closureParameters`, else `"escaping"` | `"escaping"` or `"borrowed"`: whether the package's function-typed parameters may be kept without `@:escaping` (below). |
| `warnings` | table | every warning on | A warning's name, or `all`, to `"off"`, `"warn"` or `"error"`: how this package's warnings are reported (below). |
| `outputDir` | string | `"build"`, or `"build/<variant>"` | Where builds go. An alternate manifest, `haxeon.<variant>.toml` or `haxeon-<variant>.toml`, defaults to a directory of its own (`haxeon.checks.toml` to `build/checks`), so projects that share a directory can be built and checked at the same time. |
| `dependencies` | table or array of strings | | The packages this one uses, by name. An array takes each from the workspace, as `{ workspace = true }` does. |
| `dependencies.NAME` | string or table | | One dependency. `{ workspace = true }`, or `"workspace"` for short, takes the source from the enclosing workspace's `[dependencies]` or `members`. A version range alone (`ui = "^0.3"`) is a release of the `haxeon` registry, the same as `{ registry = "haxeon", version = "^0.3" }`. A table names its source: `path`, `workspace`, `git` + `rev`, `registry` + `version`, or `haxelib` + `version`. A `path` names the package's directory, whose `haxeon.toml` or `haxeon.json` describes it, or a manifest file (`{ path = "../tools/haxeon.preview.json" }`), for a directory that holds more than one package. |
| `patch.REGISTRY.NAME` | table | | `{ path = "DIR" }`: resolve the registry package `NAME` from a local directory instead, without changing the dependencies that name it, as Cargo's `[patch]` (`[patch.haxeon]` below). Only the root project's patches apply. |
| `native` | table | | Native libraries: C and C++ `sources`, `includeDirs`, `std`, `targets`; `hxon` (`target`, optional `file` defaulting to `"native.hxon"`, `inputs`, `library` or `libraries`, `staticTargets`) built directly with Ninja (and auto-generated to CMake for app runners, with cross-package `package_deps` and `static_symbols`); `cmake` (`source`, `target`, `inputs`, `library` or `libraries`, `staticTargets`); or `cargo` (`manifest`, `library`, and optional `package`, `features`, `inputs`) for a Rust `cdylib` crate. Only one of `sources`, `hxon`, `cmake`, or `cargo` may be set. A CMake project finds those of the packages it depends on: in an app's graph their targets, otherwise their build directories in `CMAKE_PREFIX_PATH`, for `find_package` of a config each leaves there. `features` names what the libraries have, for `nativeFeatures`. `variants.NAME` is another build of them: its `cmake` or `hxon`, the `features` it has, and the `platforms` it builds for (all, when it names none). `staticTargets` (on `hxon` or `cmake`) maps each library to a static target that a console program's release build links into its executable instead, keeping only the functions the program calls plus any matching `static_symbols` / `HAXEON_STATIC_SYMBOLS`. |
| `nativeFeatures.PACKAGE` | array | | What this package uses of `PACKAGE`'s native libraries, among its `native.features`. A project is built with the variant of `PACKAGE` that has the fewest features and all that its packages use, or with the package's own build when none has. A package that depends on `PACKAGE` without saying what it uses needs all of it. |
| `nativeVariants.PACKAGE` | string | | Build `PACKAGE`'s native libraries as this variant, which its manifest names in `native.variants`. Only the root project's choice applies, and it goes before what `nativeFeatures` would choose. A program without windows needs no such choice ([NET.md](NET.md#programs-without-windows)). |
| `ffi` | table | | `imports`, `interfaces`, `projections`: FFI recipes, interface files and their projection maps ([C_HEADER_FFI.md](C_HEADER_FFI.md)). An `interfaces` entry is a path, loaded on every platform, or `{ "path": ..., "platforms": [...] }`, loaded only on the platforms it names (a portable interface serves native and Web builds alike). Each projection map names the interface it projects, so a build uses the maps of the interfaces it has, and a map of an interface no list declares is an error. |
| `app` | table | | Enables platform runners: `name` (the package's by default), `id` (reverse-domain, required), `version` (`1.0.0`), `icon` and `platforms` (at least one of `linux`, `windows`, `macos`, `android`, `web`, `ios`; acceptance by the parser does not guarantee an SDK runner). Console programs omit this section and can also build native desktop releases ([Build](cli/build-run.md#build)). |
| `format` | table | the enclosing manifest's or workspace file's, else tabs, 120 columns | `indent` (`"tabs"` or `"spaces"`), `indentWidth`, `lineWidth` ([Formatter](cli/test-quality.md#fmt)). |
| `test` | table | | Makes the project one of the tests of a workspace whose `members` find it: `name` (the package's, else the directory's), `tags`, `shards`, `cache` and `inputs`, as in `[[projects]]`. All are optional, so an empty `[test]` is enough ([Workspace](cli/build-run.md#workspace)). |
| `compatibility` | table | | `haxeon` (a version range), `targets`, `runtimeAbi`, `nativeRequirements`, `features`. |
| `publish` | `false` or table | published whole | How the package is published into a registry: `false` keeps it out of the registry; `exclude` lists files and directories left out (tests, vendored code that does not build), where a `*` segment matches any one (`libs/*/tests`), `vendor` maps a path in the published package to a directory outside it that is copied in (`{ nativekit = "../../shared/nativekit" }`). |
| `instrument` | table | everything | What `--profile=instrument` probes ([PROFILING.md](PROFILING.md)). |

A dependency written as a source table can include `platforms = ["linux", "macos", "windows"]` to limit it to those builds.
The lockfile records dependencies for all platforms. Android takes its application ID and launcher label from `[app].id`
and `[app].name`.

### The `haxeon` registry

A dependency written as a version range alone (`ui = "^0.3"`) comes from the `haxeon` registry, which is part of Haxeon's SDK
(the `registry/` directory of a release, [RELEASES.md](RELEASES.md)): the first-party packages (`ui`, `platform`, `gpu`, `editor`, `audio`, `animation`,
`nativekit`, `agentkit`, ...), versioned with Haxeon. The SDK ships them unpacked. Packages the SDK's registry lacks come from the source cache's `haxeon` index.
The release CLI writes and checks each package's checksum in `haxeon.lock`. A locked version an upgrade removed is picked again within the range,
except with `haxeon install --locked`.

`[patch.haxeon]` points a package at a directory of your own, to change it without editing the dependencies that name it:

```toml
[dependencies]
ui = "^0.3"

[patch.haxeon]
ui = { path = "../ui" }
```

The directory's manifest must name the package as the dependency does (`ui`), as a published package's does.

### Null safety

`nullSafety` defaults to `"strict"` even when the key is absent. `"strict-threaded"` also refuses to narrow mutable fields:
copy a field to a local before testing it. `"off"` disables the package rule for legacy Haxe/Haxelib packages (enforcing null
checks at boundaries into strict code). Other strings, including `"loose"` and `"warn"`, are manifest errors.

Each package uses its own setting: the root project's applies to its sources and each dependency's to its own.
A package's setting reaches what its source roots hold, by the packages its files declare: each top-level package they
declare, and the module of each file that declares none. As in Haxe,
`@:nullSafety` metadata in the source applies on top of the setting: `@:nullSafety(Off)` turns the checker off for what it marks,
and bare `@:nullSafety` and legacy `@:nullSafety(Loose)` both mean Strict. What the checker reports is in
[LANGUAGE_SUPPORT.md](LANGUAGE_SUPPORT.md#null-safety), "Null safety".

### Closure parameters

`closureParameters` says what the package's function-typed parameters may do without a mark. `"escaping"`, the
default, lets a body keep each one past the call unless an inherited contract forbids it.
With `"borrowed"`, a required, non-null function parameter is borrowed for the call unless marked `@:escaping`.
Keeping a borrowed callback fails with `E1034`. Optional and nullable callbacks are not subject to this borrowing
rule. Any other setting is a manifest error.

A package's setting covers the modules its source roots hold, and reads its function types the same way. The types
stay the ones other packages write: `(Int, Int) -> Int` is one type in every package, the mark counting only on an argument
that is itself a function. Where an `"escaping"` package's method overrides or implements a method of a `"borrowed"` one, it
is checked against that method: its callers may pass a closure that lives only as long as the call, so keeping it is an
`E1034` that names the method. A lambda follows the function type it is typed against, whichever package wrote it.

### Warnings

`warnings` sets how the package's own code reports each warning: `"off"` leaves it out, `"warn"` (the default) reports it,
and `"error"` fails the build with it. The names are those in [ERRORS.md](ERRORS.md) (`null-default` is `W1001`,
`static-init-cycle` `W1002`, `lost-struct-change` `W1004`, `unused-local` `W1005`, `unused-private`
`W1006`, `unreachable-code` `W1007`, `hidden-builtin-type` `W1008`, `dynamic-non-null` `W1009`, `throw-non-exception`
`W1010`, `catch-dynamic` `W1011`, `live-no-gc-box` `W1012`, `shader` `W4001`), and `all` sets every warning before a named one refines it:

```toml
[warnings]
all = "error"
unused-local = "warn"
```

Each package's setting reaches its own sources, as `nullSafety`'s does. A dependency from a path or the workspace reports
its warnings by its own setting; one fetched from a registry, git or Haxelib reports none, since the project cannot change
its code. `haxeon build -W` and `haxeon check -W` apply after the setting ([Build](cli/build-run.md#build)), and
`@:noWarning` on a type, field or function silences warnings inside it ([LANGUAGE_SUPPORT.md](LANGUAGE_SUPPORT.md)). A
level changes only what is reported: the build makes the same output, and a change of levels compiles nothing again.

### Module boundaries

Each `[[boundaries]]` table says what a set of modules may not reach, through any chain of imports.
[`haxeon lint`](cli/test-quality.md#module-boundaries) checks them.

```toml
[[boundaries]]
name = "core"
roots = ["game.core.*"]
deny = ["game.render.*", "game.net.Socket"]
allow = ["game.render.Color"]
```

| Key | Type | Meaning |
|---|---|---|
| `name` | string | What a finding calls the boundary; unique in the manifest. |
| `roots` | strings | The modules checked, with everything they depend on. At least one. |
| `deny` | strings | What they may not reach. At least one. |
| `allow` | strings | Exceptions to `deny`. Each must match a denied module that is reached. |

An entry of `roots`, `deny` or `allow` is a module's name (`game.net.Socket`) or `package.*`, every module below that package.
A `package.*` in `roots` ranges over the modules of the project and its dependencies; name a standard library module in full.
Boundaries are the manifest's own: a workspace's `[defaults]` and a package's dependencies add none.

## How commands find the manifest

A command run in a directory uses that directory's manifest. `--project PATH` names a manifest file or a directory holding
one. A dependency's, a workspace member's and a tests project's (`tests/` beside the project, for `haxeon test`) manifest is
found the same way, so a TOML project can depend on a JSON package and the other way round. `haxeon fmt`, `haxeon lint` and the
language server walk up from a source file to the nearest directory with a manifest.

The TOML reader is the standard library's `std.toml.Toml` (TOML 1.0, errors with line and column), so a manifest error says
where: `Could not parse app/haxeon.toml: line 4, column 9: expected ] after the table name`.
