# 5. Compilation units and the link step

Date: 2026-11-11

## Status

Partially implemented (Migration Steps 1–3 landed; Steps 4–5 remaining).

- **Step 1 (landed):** versioned `.hxcu` artifact format (`CompilationUnitArtifact`), deterministic binary codec
  (`CompilationUnitCodec`), content-addressed disk cache (`CompilationUnitCache`) with atomic writes and bounded
  eviction (`prune`), and round-trip/determinism tests (`CompilationUnitArtifactMain`).
- **Step 2 (landed):** `stdlib` compilation unit capture/loading (`CompilationUnitBuilder`, `CompilationUnitLoader`,
  `CompilationUnitSession`), `--unit-cache=<dir|off>` driver integration, and byte-identical reuse tests
  (`CompilationUnitReuseMain`).
- **Step 3 (landed):** multi-package dependency units (`--package-root` / `--dependency-root` discovery with parallel
  per-package source digesting, deterministic topological ordering, units merged at load, `haxeon build`
  default `--unit-cache` / `HAXEON_UNIT_CACHE`, and bounded post-save cache eviction).
- **Steps 4–5 (remaining):** parallel compilation of independent units and CI/shared remote cache distribution.

It turns ADR 0003 §11 ("separate compilation by package") into a design. Its prerequisites are ADR 0003 M2 (passes as a
summary plus a local rewrite), M3 (structured identities), M4 (one dependency engine, per-module visibility) and §13
(explicit providers, reachability first).

## Context

A cold build of `materia/app` compiles every package from source in one process: the stdlib, nativekit, cadkit,
machinekit, materia and the app. On 2026-11-10 that took about 50 to 60 s and allocated about 31 to 33 GB, on one thread.
Most of that code is library code that rarely changes.

What persists across processes today:

- the fingerprint that skips a build whose inputs are all unchanged;
- the identity state for live patching.

Nothing parsed, typed, lowered or encoded survives a process. Any change means a full cold build.

The analyses that make the output good are whole-program:

- reachability pruning;
- dispatchers built over all types;
- interface tables;
- generic specialization;
- the enum and closure classification;
- cross-package inlining.

So the runtime model of .NET, separately loaded assemblies linked by the JIT, does not fit. HashLink needs one bytecode
module with dense global tables, and hot reload patches that one module. A single Wasm module is also what we ship and
optimize.

## Decision

### 1. Compile per unit, link once

A unit is a package: a library or the app, as `haxeon.json` declares it. The stdlib is one unit.

Each unit is compiled into a unit artifact, and a link step combines the artifacts into the one `.hl` or `.wasm` the
targets need. This is the C object file or Rust `.rlib` model, not runtime-loaded assemblies. The output module stays as
it is today.

### 2. What a unit artifact contains

1. **Interface**, the equivalent of a reference assembly:
   - exported declarations, signatures and type layouts;
   - generic definitions that dependents instantiate;
   - bodies dependents may inline (as Rust exports MIR for generics and inline functions);
   - the summaries other units' passes read (ADR 0003 §4).
2. **Implementation**: the unit's functions after its own passes, in relocatable form. Operands are recorded symbol
   requests, not absolute indices (the relocatable lowering of M0). Debug locations are relative to their function (the
   position-independence item).
3. **Tables**:
   - providers, as (type, operation) pairs (ADR 0003 §13);
   - roots: `@:keep`/`@:expose`, static initializers, native callbacks;
   - the natives the unit needs;
   - the runtime modules it uses.

The format is versioned binary, written with the existing codec style (`IrBodyCodec`). It is deterministic, so
equal inputs give byte-equal artifacts.

### 3. Cache key and invalidation

An artifact is addressed by a hash of:

- the unit's sources;
- the compiler version;
- the target profile and options;
- the **interface** hashes of the units it depends on, never their implementation hashes.

A dependency whose implementation changes but whose interface does not leaves its dependents' artifacts valid. Artifacts
live in a content-addressed cache directory, shareable between worktrees, machines and CI.

### 4. What runs where

| Per unit | At link time |
|---|---|
| parse, typing, IR generation | resolving units, instantiating generics at use and folding duplicates |
| the unit's local and summary-based passes | the whole-program steps: reachability (§13), dispatchers and helpers from the provider tables, interface tables, enum and closure classification over the reachable program |
| relocatable lowering | assigning dense indices and encoding |

Cross-unit inlining uses the exported inline bodies.

A pass that cannot be expressed as a summary plus a local rewrite runs at link time. The ADR 0003 M2 inventory decides,
per pass, which side it belongs to.

### 5. Warm builds and the editor

The warm worker keeps its in-memory caches. Unit artifacts are the cross-process layer underneath, so a fresh worker
starts from the artifacts instead of from source. The language server uses unit interfaces for dependencies, and the
full analysis only for the workspace's own units.

### 6. Hot reload

The link output is the module that gets published and patched, as today. Patches are computed against the linked module.
Unit boundaries change nothing for the live host.

## Prerequisites

1. **Per-module visibility (ADR 0003 M3/M4).** Today alias resolution keys on every alias in the program, and signature
   inference runs over the whole program. A unit can only be compiled against interfaces once name resolution depends on
   what the unit imports.
2. **Summaries (M2).** The inliner, scalar arguments and the classifications need exported summaries, or they move to
   link time.
3. **Providers and reachability first (§13).** Dispatchers and helpers are assembled at link time from what each unit
   declares.
4. **Stable identities (M3)** and position-independent IR. Names and debug data in a unit cannot depend on source offsets
   or on the order of the whole program.
5. **Codecs for typed and interface data.** IR and lowered code have codecs; typed trees and declarations do not.

## Migration

1. **[Landed]** Specify the `.hxcu` artifact format, deterministic binary codec (`CompilationUnitCodec`), and
   content-addressed cache (`CompilationUnitCache`, including bounded `prune` eviction) with round-trip and determinism
   tests (`CompilationUnitArtifactMain`).
2. **[Landed]** **First unit: the stdlib.** Capture and reuse the `stdlib` unit across fresh sessions via
   `--unit-cache=<dir|off>` (`CompilationUnitBuilder`, `CompilationUnitLoader`, `CompilationUnitSession`), verified
   byte-identical to uncached builds in `CompilationUnitReuseMain`.
3. **[Landed]** **Library packages as units.** Discover `--package-root` / `--dependency-root` packages (with parallel
   per-package source digesting and deterministic topological ordering), persist per-package `.hxcu` units that a build
   merges as it loads them, wire default `--unit-cache` / `HAXEON_UNIT_CACHE` in `haxeon build`, and enforce bounded
   cache eviction after saves.
4. **[Remaining]** Parallel compilation of independent units. This needs the allocator work, because HashLink
   allocation takes a lock.
5. **[Remaining]** The cache shared through CI.

### What a unit holds

A unit holds its own modules and no other package's code. For the functions its code uses elsewhere it lists their names, by
module (`UnitSelector`, `CompilationUnitTables.requiredFunctions`). A build types the ones it reaches that no unit has.

A unit was saved by whichever program compiled it first, so nothing in it says what another program reaches, and what one build
alone says (its modules, entry and order, the facts of its other packages) is not in it. The first build from units follows what
its own program reaches (`ProgramUnits.RestoredReach`): from its roots through the stored bodies, and on from each function
typing makes. It leaves out the other bodies, the structures they met, the functions they ask for, and the generated classes
and enum specializations only they name (`RetentionDemand.ReachedDemand`). Following the program needs the syntax of its
modules, so such a build parses them. It does not type them. Its output is the one a build without units makes.

A generic specialization lives with its declaration, so a program's `Map<app.Key, Int>` functions are in a standard library
module. A unit leaves out the generated functions whose code uses a package the unit does not depend on: they would make the
unit depend on the program that saved it. The build that needs them makes them again.

To tell what changed in a package whose own unit is gone, a unit also keeps digests of the declarations of the packages it
depends on and of the program's own modules, and of no other package.

A unit serves every program whose sources of that package are the same. Its key therefore hashes the text on disk of its
modules, not text the build generated in their place, and what a module's bodies read of static extensions is what its own
`using` and the `@:using` of its own types say: another package's `@:using` changes the shape of the type it is on, which only
the bodies that read that type record.

A save writes one unit at a time, keeps only its header, and collects as it goes, so its memory follows the largest unit and
not their sum. A compile in a process of its own saves them once the program's tables are made, then lets go of the session it
kept for them, before the passes over the whole program (`Compiler.savesUnitsAfterTables`).

The cache stays within 512 MiB. The units one build uses are never evicted by that build, so the build itself stays within the
limit: once a unit does not fit with those before it, neither it nor the ones after it are saved.

### Which builds read units

Every non-live compile of `haxeon build` reads and writes them, in a compile server or in a process of its own
(`HAXEON_COMPILER_SERVER=0`), a package's as much as the program's. The compiler version in a key is the identity of the
compiler's sources, not of the program they were built into, so both find the same units.

A `--compile-unit` compile type-checks its whole package, which a program's build that saves the same unit does not. When one
reports no warning, a `.checked` file beside the unit records the warning settings it ran with, and later compiles of the same key
and settings write their stamp and stop there. A build in a new directory thus pays for a package only when it changed.

A unit's key covers the FFI files its package and that package's dependencies declare (`--ffi-owner=NAME=PATH`), so a program and
a package's own compile, which see different sets of packages, agree on it.

A lookup that misses the writable cache tries the read-only layers: the directories `HAXEON_UNIT_CACHE_READONLY` lists, then
`<sdk>/unit-cache`, which `haxeon dev build-stdlib-cache` fills with the standard library's units for both build modes. A build
that finds a unit there does not copy it.

## Consequences

- **Faster everyday cold builds.** Unchanged packages come from the cache, so a cold build costs roughly what its changed
  packages cost, plus the link.
- **Parallelism** between independent units, which a single-program compile cannot offer.
- **An interface boundary between packages.** Cross-package optimization is limited to what interfaces export. This is a
  deliberate trade-off, made explicit per pass.
- **More formats to maintain**: the artifact codec, versioning and cache eviction.
- **Rejected alternatives:**
  - **Runtime-loaded modules (the .NET model)** do not fit HashLink's single-module tables or our whole-program
    optimizations.
  - **Caching only the final module** saves nothing when anything changes.
  - **Caching per function** gives finer granularity, but its cache keys need the whole program's analyses first, so it
    does not bound cold cost (2026-11-10 finding).
