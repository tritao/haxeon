# Project tools: commands from packages, pinned per project (design note)

Status: proposed, not started. Nothing below is implemented.

A project tool is a command a package provides, which a project pins like a dependency and runs through `haxeon`: a
code generator, a linter rule set, a migration script, an asset packer. The model is .NET's local tools
(`dotnet tool restore`, `dotnet tool run`): the project's manifest lists the tools and their versions, the lockfile pins
them, one restore makes them runnable, and every checkout (a teammate's, CI's) runs the same build of the same version.
Go's `tool` directive and npm's `devDependencies` plus `npx` are the same idea.

What Haxeon has today: `haxeon NAME.hx` runs a one-file script (`tools.ScriptRun`), and `haxeon dev tool-path` builds an
entry point of the Haxeon checkout to HashLink bytecode and caches it by content (`tools.dev.ToolArtifacts`). Neither is
for a package someone else wrote and versions. The cache behind `tool-path` is the restore step this note builds on.

## Goals and non-goals

- A tool runs at the version the project pinned, whatever is installed globally, and the same on every machine.
- Restoring is one idempotent command; once restored, running a tool needs no network and builds nothing.
- A tool's dependencies never join the project's package graph, and two tools never constrain each other.
- Package code runs only when the user asks for that tool by name.
- Not in scope: tools installed for the user rather than a project (`dotnet tool install -g`), tools the build runs on
  its own (code generation during `haxeon build`), and native or AOT tool executables. Each is a later step on the same
  cache (Rollout, step 6).

## A package that provides commands

A package declares its commands in its own manifest, one entry point each. A package can be a library and a tool at once;
its commands are built separately from anything a project imports from it.

```toml
[package]
name = "protogen"

[commands]
protogen = { entry = "protogen.cli.Main", description = "Generate Haxe types from .proto files" }
protogen-check = { entry = "protogen.cli.Check" }
```

```json
"commands": {
  "protogen": { "entry": "protogen.cli.Main", "description": "Generate Haxe types from .proto files" },
  "protogen-check": { "entry": "protogen.cli.Check" }
}
```

A command name is lowercase letters, digits and `-`, as the CLI's own commands are. `entry` is a class with a `main`,
resolved in the package's `sourceRoots`. `haxeon package check` checks both, and that every entry builds for HashLink.
`haxeon publish` publishes the table with the release, so the registry index can say that a release provides commands.

A tool package is pure Haxe in the first version: a package whose graph has a `[native]` section or `ffi` recipes is
refused as a tool (restore names it), since native providers run a C toolchain or CMake on the user's machine at restore
time. Its program reaches the host through `std` only, on the SDK's VM.

## Pinning tools in a project

A project lists the tools it uses in a `[tools]` table. Each value is a dependency source, written exactly as in
`[dependencies]` (a registry range alone, or a `registry`, `git` + `rev`, or `path` table), so there is one grammar for
"where a package comes from":

```toml
[tools]
protogen = "^2.1"
assetpack = { registry = "local", version = "^0.4" }
migrate = { git = "https://example.org/migrate.git", rev = "v1.0.0" }
gen = { path = "tools/gen" }
```

```json
"tools": {
  "protogen": "^2.1",
  "assetpack": { "registry": "local", "version": "^0.4" },
  "migrate": { "git": "https://example.org/migrate.git", "rev": "v1.0.0" },
  "gen": { "path": "tools/gen" }
}
```

The key is the package's name, not a command's: a package with several commands is pinned once and provides them all.
`haxeon add --tool NAME` writes an entry the way `haxeon add NAME` writes a dependency, at the newest release that is not
yanked; a tool is removed by deleting its entry, as a dependency is.

In a workspace, the root manifest's `[tools]` apply to every member; a member's own `[tools]` adds to them and may not
pin a tool the root pins (one version per name per workspace, so a command means the same thing in every directory).

## Version resolution

- **Each tool is its own graph.** A tool's package and its dependencies resolve as a separate root, with the resolver the
  project's dependencies use, but never unified with the project's graph or another tool's. `protogen` may use `json 1.x`
  while the project uses `json 2.x`. This is what makes a tool's behaviour independent of the project that runs it.
- **The lockfile pins it.** `haxeon.lock` (JSON, `project.PackageLockfile`) gets a `tools` array beside `packages`, one
  entry per tool: the requested source, the resolved version or Git commit, the release checksum, and the resolved graph
  below it with the fields a `packages` entry has. The lockfile's `version` goes up with it. `haxeon install` resolves new or changed `[tools]` entries along with dependencies; `--locked` rejects a
  `[tools]` change and restores exactly what the lockfile records.
- **Updates are explicit.** `haxeon update` updates tools with everything else within their ranges; `haxeon update NAME`
  updates one. A yanked locked release still restores (with a warning), as a yanked locked dependency does.
- **Compatibility gates it.** A release's `[compatibility] haxeon = ...` range is checked against the running SDK at
  resolve time, before anything is fetched or built.
- **Command collisions are errors.** Two pinned tools that provide the same command name stop `install` and name both
  packages; the project removes one. There is no precedence order to learn.

## Restore: building into the content-addressed cache

`haxeon tool restore` makes every pinned tool runnable: it fetches each tool's sources (registry releases verified
against their checksums, Git sources at the locked commit) into the source cache every package already uses, then builds
each command to HashLink bytecode in release mode (`ToolArtifacts.BUILD_MODE`'s reasoning holds: smaller and quicker to
load, traces still name functions and lines).

The build goes into a content-addressed tool cache, `~/.haxeon/cache/tools` (`platform.UserCache`, overridable with
`HAXEON_TOOL_CACHE`), under a key that is the digest of:

- the checksums of every package in the tool's locked graph (a path tool: the digest of its files, as `ToolArtifacts`
  hashes the files under its class paths),
- the command's entry class,
- the SDK's compiler identity and standard library (what `haxeon --version` names), and the runtime ABI,
- the build mode and a format number bumped when the key's layout changes.

That is `ToolArtifacts`' key with "the checkout's sources and the checked-in compiler" replaced by "the locked graph and
the SDK's compiler". Its other rules carry over as they are: a build goes to a temporary file renamed into place, so a
reader never sees a partial one; two restores that miss at once both build and the second rename is dropped; entries are
never modified after they are written. Since the key covers everything the build reads, two projects that pin the same
tool on the same SDK share one build, and an SDK upgrade rebuilds tools on their next restore instead of running
bytecode the new VM may not load.

Pruning differs from `ToolArtifacts`, which keeps the newest three builds per entry: a project tool's entry is kept while
any lockfile that names it is used. Each restore and run touches the entry's timestamp, and entries untouched for 30 days
are removed, as script caches are (`tools.ScriptRun`). `haxeon clean --tools` empties the cache.

Restore is idempotent and does nothing when every key is present. `haxeon tool run` restores the one tool it needs when
its entry is missing, so restore is never a required ritual locally; CI runs `haxeon tool restore --locked` once, so a
missing lockfile entry fails early instead of resolving during a job.

## Running a tool

```sh
haxeon tool run protogen --out src/gen schema/*.proto
haxeon tool list                 # each pinned tool: version, commands, restored or not
haxeon tool restore [--locked]
haxeon tool path protogen        # the bytecode's path, for scripts that start it themselves
```

`haxeon tool run COMMAND [arguments]` finds the project from the working directory the way every command finds the
manifest, looks the command up among the pinned tools, and runs its cached bytecode on the SDK's VM with the arguments
verbatim, the caller's working directory, standard streams and environment, and the command's exit status as its own.
Everything after the command name belongs to the tool: `haxeon tool run protogen --help` is the tool's help. The tool is
told where the project is with `HAXEON_PROJECT_DIR`, since its working directory may be a subdirectory.

There is no bare `haxeon protogen` shorthand. A shorthand makes every future built-in command a possible break for some
project, and makes the CLI's own command list depend on the directory it is run in. `haxeon tool run` costs eleven
characters and means one thing; a project wanting short names can put them in its own scripts.

## Isolation and security

Running a tool is running package code with the user's privileges. That is new for Haxeon: today a build compiles
packages but never runs their code on the developer's machine (no macros, and the Haxelib adapter refuses `extraParams`),
except for native providers' C toolchains. The rules keep that surface explicit and small:

- **Code runs only on `haxeon tool run`.** Restore fetches and compiles; it runs nothing from the package (no install
  scripts, no hooks, and no native providers, since tool packages are pure Haxe). `haxeon build`, `install` and the
  language server never start a tool.
- **What runs is what was locked.** Registry releases are immutable and checked against the lockfile's checksums; Git
  sources run at the locked commit, never a moving branch; a lockfile change shows in review like any other.
- **Path tools are trusted code.** A `path` source is the project's own code and is hashed, not checksummed.
- **Tools do not see the build's state.** A tool runs in its own VM process with its own heap; it gets no compiler
  session, build cache handle or credentials from `haxeon`. It reads the project through the file system like any
  program.
- **No sandbox in the first version, said plainly.** A tool can read and write what the user can. The docs say so in the
  `[tools]` reference. A later capability list in `[commands]` (file system roots, network) enforced by the runtime's
  `std` layer is possible once `std.fs` and the network modules route through one place, but a partial sandbox that
  looks like a security boundary is worse than none.
- **The cache is not trusted input across users.** It lives under the user's home with the user's permissions; a shared
  `HAXEON_TOOL_CACHE` is the operator's choice, as a shared build cache is.

## Rollout

1. **Share the cache core.** Move `ToolArtifacts`' key digest, temporary-file publish and pruning into one place both
   `haxeon dev tool-path` and project tools use, with pruning as a policy (newest-N for the checkout, last-use age for
   projects). `dev tool-path` returns byte-identical paths before and after.
2. **`[commands]` and path tools.** Parse and check `[commands]` (`haxeon package check`), accept `[tools]` entries with
   `path` sources only, and add `haxeon tool run` and `tool list`. No lockfile changes yet; this proves the build and run
   path on the repository's own examples.
3. **Registry and Git tools.** Resolve each tool as its own root, write the lockfile's `tools` entries, add `tool restore`
   with `--locked`, `add --tool` and `update NAME` for tools, and the collision and compatibility errors.
4. **Docs and templates.** A `[tools]` section in the manifest reference, a Tools page in the CLI reference, and the
   security section above in user-facing words; `haxeon doctor` reports tools pinned but not restored.
5. **A first-party tool package** published to the `haxeon` registry, to exercise publishing `[commands]`, the index
   field, and CI's `tool restore --locked`.
6. **Later, each on the same cache:** AOT builds of a tool (keyed also by toolchain and target) for start-up time; tools
   the build runs as generators, declared as build steps that name a pinned command; user-global tools.

## Open questions

- Whether `[tools]` belongs in a workspace's members at all, or only at the root (simpler, and what one version per name
  implies anyway).
- Whether `haxeon tool run` should restore missing tools silently or ask first when the source is a registry not yet in
  the source cache (it needs the network then).
- Whether a tool may depend on a package that has `[native]` when the SDK ships that native already (the UI packages,
  say), or whether pure Haxe stays the rule until a capability model exists.
