# Architecture

## 🧭 What Haxeon is

Haxeon is both a focused Haxe-compatible language implementation and a live
execution environment built on a patchable HashLink runtime.

For the initial HashLink load, the compiler emits bytecode as module sections.
Compatible edits send changed sections and identify removed ones. The runtime
links the patch against the running module, validates it and JIT-compiles the
changed code before publishing the update as one transaction.

Haxeon is not currently a drop-in replacement for the complete Haxe compiler.
Language and standard-library coverage are still expanding, and edits that
change the live module's structure may require a reload.

## 🏗️ How it works

```text
Haxe-compatible source
        │
        ▼
 Lexer → Parser → Type checker
        │
        ▼
 Immutable SSA IR
        │
        ▼
 HashLink lowering and assembly
        │
        ├── Initial build ──→ HashLink bytecode module (.hl)
        │                      + Haxeon identity manifest
        │
        └── Compatible edit → Haxeon patch
                               │
                               └── validate → stage → commit
```

The implementation uses three short format names:

- **HLB 9** stores the module sections in a `.hl` file, for both plain and
  live builds. Use the bundled VM: its loader links these sections
  (`vendor/hashlink/src/link.c`). Stock HashLink cannot read this format.
- **HLI 4** records the module identity, revision and initializer name.
- **HLP 14** carries the identity and revisions, changed and removed sections,
  renames, stored-closure guards and migrations (`HlSectionPatch`).

The frontend is divided into parsing, declaration and type checking, and IR
generation. Modules retain their source, tokens, syntax trees, typed trees,
dependencies, diagnostics, and generated IR. Body and signature fingerprints
allow Haxeon to reuse unaffected artifacts and propagate invalidation only where
required.

IR values are immutable SSA definitions. Assignments create new values, while
condition joins and mutable loop headers receive explicit, predecessor-complete
phi nodes. The HashLink backend eliminates those phis on incoming edges with
parallel-copy snapshots, emits real `OLabel` block markers, and leaves no SSA
constructs in the serialized bytecode module or patch.

The compiler can also lower the IR to C (`hlc`) or experimental `wasm32` or `wasm-gc`;
see [`internals/WASM_BACKEND.md`](internals/WASM_BACKEND.md) for the representation
boundary, linear-memory and collector contracts, GC target, and test commands.

## Compiler packages and layering

`compiler.core` (`src/compiler/core`) is the bottom of the compiler: source files and spans (`Source`), diagnostics
(`Diagnostic`, `NameMarker`), qualified names, provider operations (`Provides`), preallocated arrays, request cancellation
(`CancellationToken`, `CancellationError`), how a compile presents what it says (`Verbosity`, `DiagnosticFormat`, `ReportStyle`),
`@FILE` arguments (`ResponseFile`) and the allocation and IR pass meters. Every other compiler package may import it, and it
imports nothing else from the compiler.

The main path is `core` → `syntax` → the front end (`types`, `semantic`, `modules`, `runtime`
and `ffi`) → `ir` → `abi` → the backends → `compilation` and the root `Compiler` → `service` → `protocol` → `driver`.
The query engine (`compiler.query`) supports reuse across stages. The HashLink and Wasm backends
implement `compiler.backend.Backend`; the C backend shares HashLink assembly through `HlcBackendSession`.
A name the IR and a backend both use, such as `IrProgramAssembler.LIVE_INITIALIZER` or
`IrReceiverCheck.CHECK_FIELD`, is declared in `ir` and read by the backend. Which value places can live in registers is
answered in `ir` (`IrScalarValuePlaces`): `IrScalarArguments` and HashLink lowering (`HlScalarValueLocals`) both ask it, so `ir`
no longer imports HashLink lowering. The exceptions that remain: `ir` imports
`runtime` and `ffi` and is imported by `runtime`, `ffi`, `modules.ModuleState` and `semantic.SemanticAssembly`;
`semantic.SemanticAssembly` and `modules.CodeIdentityTable` import `compilation.CompilationContext`, which refers back to the root
`Compiler`; `runtime.CompilerIntrinsics` also names types declared beside the root `Compiler`; and
`syntax.Parser` calls `types.analysis.LocalBindingChecker`, a `BindingWalker` subclass.

`compiler.driver` is for running the compiler as a command or a server, and `src/build` and the language servers take nothing
of it; `tests/tooling/BackendBoundary.hx` checks this. The two ways of talking to a compiler process are in `compiler.protocol`
(`CompilerServerProtocol` with its response reader, and `CompilerBatch`), below `driver`. A value or utility that a host of the
compiler also needs belongs in a lower package.

`compiler.formatter` and `compiler.doc` sit beside this chain. The language service uses the formatter;
the editor and API documentation share the documentation model.

## Source map

Entry points under `src/`:

| File | What it is |
|---|---|
| `compiler/driver/SimpleMain.hx` | The command-line compiler that produces a complete HashLink module. The test driver compiles its program cases with it. |
| `editor/lsp/LspMain.hx` | The Language Server Protocol server, over stdio. |
| `editor/debug/DebugAdapterMain.hx` | The Debug Adapter Protocol server, over stdio. |
| `editor/EditorServiceMain.hx` | A JSON-lines language service for a Pragtical host process. |
| `cli/ffi/ImportMain.hx` | The C and C++ header importer, which writes HXI. |
| `cli/ffi/AuditMain.hx` | The cross-target C ABI auditor. |
| `cli/ffi/CheckMain.hx` | The HXI direct-call report. |
| `cli/ffi/ProjectMain.hx` | The Haxe generated for HXI interfaces. |
| `cli/LintMain.hx` | The lint rules that need the compiler's analysis (`haxeon lint --only unbound-local`, `module-namespace` or `throw-non-exception`, and the part of `function-lambda`'s fix only a lambda's type settles; `lint.TypedLint`), through the language service. |

The project CLI (`cli.Cli`), the compiler CLI (`compiler.driver.CompilerMain`) and the build workflow
(`cli.dev.BuildMain`) are started by main class, through `scripts/haxeon` and the tool cache
([DEVELOPMENT.md](DEVELOPMENT.md#prebuilt-tools-haxeon-dev-tool-path)).

Folders of `src/`. From `compiler/` to `cli/`, each may use the ones above it and never one below it (`cli.CompilerExecutable`
starts the LSP server, `editor/` imports nothing of `cli/`). `profiler/` uses only `compiler/`:

| Folder | Holds |
|---|---|
| `compiler/` | The compiler. Its packages are in the next table. |
| `platform/` | What a build runs on and for: targets and their layout, the toolchain's versions, the user cache, and running processes. |
| `project/` | `haxeon.toml` and `haxeon.json` manifests, package resolution, the lockfile, the SDK's location, and source acquisition from paths, git, haxelib and the registry. |
| `build/` | Project builds (`ProjectBuild`), build plans and the artifact cache, the client of the compiler worker, and the native CMake build. |
| `workspace/` | The files of a workspace and the projects that own them, for lint and the editor: source discovery, `ProjectWorkspace`. |
| `lint/` | The lint rules and `haxeon lint` (`LintCommand`). |
| `editor/` | Editor adapters: the JSON-lines protocol, the LSP server's pieces (`lsp/`), and the debugger with its DAP server (`debug/`). |
| `cli/` | The project CLI (`Cli`), the live host, the Android build and patch commands, the FFI tools (`ffi/`), the heap inspector, and `cli/dev`: the `haxeon dev` commands for this checkout, with the build and bootstrap workflow (`cli.dev.BuildMain`). |
| `profiler/` | The profiler session: capture decoding, symbolization and aggregation, and its view (`ProfilerService`, `ProfilerViewModel`). |

Packages of `src/compiler/`, bottom layer first:

| Package | Holds |
|---|---|
| `core` | Sources and spans, diagnostics, qualified names, cancellation, meters. |
| `syntax` | Lexer, parser, AST, conditional compilation. |
| `types` | Types, the typed AST, typing of declarations and bodies (`typing/`), and checks over typed code (`analysis/`). |
| `semantic` | Module analysis, declaration owners, aliases, dependency scanning, invalidation, generic specialization. |
| `modules` | Per-module state, the module graph, source loading, the code identity table. |
| `runtime` | What the compiler knows about the runtime: the native registry, intrinsics, runtime shapes and types. |
| `ffi` | C and C++ header import through clang, HXI, projections, the C header emitter. |
| `ir` | The SSA IR, `IrGenerator`, the whole-program passes and `IrPipeline`, the inliner, the verifier, the IR codec. |
| `abi` | Descriptions of every runtime-visible declaration (`RuntimeAbi`) and `PatchPlanner`, which decides whether an edit can patch or needs a reload. |
| `query` | Session queries and dependency tracking (`QueryDatabase`, `ReadFilter`), persistent results (`QueryStore`, `StoredBackendUnits`) and their directory on disk (`QueryStoreFiles`). |
| `backend` | The `Backend` interface, target parsing (`BackendTargets`) and the linear-memory contract. |
| `backend/hl` | HashLink lowering (`lower/`), incremental assembly (`incremental/`), module sections and patches (`HlSectionWriter`, `HlSectionPatch`), persistence (`persistence/`). |
| `backend/c` | C source emission (`HlcModule`, `HlcFunctionLower`) and build manifests. |
| `backend/wasm` | Wasm lowering, linear memory (`linear/`, `wasm32`) and GC (`gc/`, `wasm-gc`). |
| `compilation` | One build: `CompilationPipeline`, `FrontendCompilation`, backend sessions, candidate and publication transactions. Also what hosts of a build share: loading a source manifest (`SourceManifestLoader`) and a compiler process's collector policy (`ProcessMemory`). |
| root | `Compiler`, the session that holds the last successful build, and `Frontend`, a stateless path from source text to IR. |
| `service` | The language service, the REPL, the import lints, and what an editor asks of a check's session (`EditorMessages`). |
| `protocol` | What a client and a compiler process exchange: the compile server's wire format (`CompilerServerProtocol`, `CompilerServerResponses`) and the batch file of a one-shot compiler (`CompilerBatch`). |
| `driver` | The command line and server: one-shot compiler, `CompilerDriver`, `CompilerSession` and the compiler's arguments. |
| `formatter`, `doc` | Source formatting; documentation comments, API model, JSON writer and coverage checks. |

The rest of the repository:

| Path | Holds |
|---|---|
| `stdlib/` | Standard library: Haxe compatibility APIs, `haxeon.*`, `std.*` (including modules and plugins in `std/code/` and dynamic calls in `std/ffi/`) and runtime support in `runtime/`. |
| `native/` | C sources: the runtime compiled into the HashLink VM (`runtime/`), the runtime linked into every `wasm32` module (`wasm/`), and code both share. |
| `vendor/` | Pinned dependencies: the HashLink fork with the patchable runtime and JIT, the HashLink debugger, libffi, NativeKit, and the vendored `format` library. |
| `bootstrap/` | The checked-in compiler, `compiler.hl`, and its digest, `stage0.txt`. It builds everything else ([below](#how-haxeon-builds-itself)). |
| `packages/` | Optional native integration libraries (UI, GPU, audio, platform and others); see [`packages/README.md`](../packages/README.md). |
| `native/android/`, `extensions/vscode/` | The Android host (Gradle) and the VS Code extension. |
| `tests/`, `benchmarks/` | Test suites, listed in `tests/suites.txt`, and benchmarks. |
| `scripts/`, `cmake/` | Launchers and wrappers; the native build and the pinned tool bootstrap. |

## How Haxeon builds itself

The compiler is a Haxeon program, and Haxeon is the only compiler that builds it. `bootstrap/compiler.hl`, stage 0, is this
compiler as bytecode, run on the VM the native build makes from C. It compiles the CLI, the compile server and every tool from
`src/`. For the self-hosting check, stage 0 builds the compiler, that build compiles the sources again, and so on until two builds
in a row are the same bytes (`scripts/check-self-hosting.hx`, in CI). `haxeon dev bootstrap` makes that fixed point the next stage 0.

So `src/` may use Haxeon-only features (`struct`, `Arena`, `BytesView`, `StringView`, `@:noGc`, `std.*`) once stage 0 compiles them.
The fixed point shows that the stages agree, not that they are right; what checks that is the program suite, compiled by the
self-hosted compiler, and the differential tests, which compare what programs do with stock Haxe. Stock Haxe has no other part in the
build. The limits and the remaining uses are in [DEVELOPMENT.md](DEVELOPMENT.md#bootstrapping-and-self-hosting).

## The backend session

The target name is parsed once into a `BackendTarget` (`compiler.backend.BackendTargets.parse`): by `Compiler.configure` from the
`target` define, which keeps it as `Compiler.backendTarget`, and at the command line's edge (`CompilerArguments`, `CompilerSession`).
Everything after that switches on the enum; nothing compares target strings.

A compilation session has one backend, `Compiler.backend` (`compiler.compilation.BackendSession`), chosen by the target. The pipeline
gives the final IR to `backend.assemble`, and the result's `BackendArtifact` is `CompileResult.artifact`: a HashLink build's module,
module sections, function indices, runtime identity (HLI) and patch (HLP), a Wasm module, or generated C files. The interface
names no backend: each artifact is its own class (`HlArtifact`, `WasmArtifact`, `HlcArtifact`). Read the matching one with
`BackendArtifacts.hashLink`, `BackendArtifacts.wasm` or `BackendArtifacts.c`, or with that class's `of` in code that must link
only its backend.

- `HashLinkBackendSession` owns the assembler of the last successful build (layout, stable ids, revisions) and the lowered-function
  cache. It plans and assembles the module and encodes the patch; a plain build writes what the entry reaches (`HlPlainBuild`).
- `HlcBackendSession` reuses a matching C build manifest when possible. Otherwise it uses plain HashLink assembly
  to decide layouts and slots, then lowers to C against that symbol table.
- `WasmBackendSession` runs the Wasm backend on the final IR during the build; a Wasm build runs no HashLink assembly. It owns the
  module it built last (a build whose IR and options are the ones that module was built from gets the same bytes) and the Wasm patch
  state (`patchBase`, `patch`), which keeps its own identities for now. The request's Wasm options reach it through
  `Compiler.backendOptions`. A Wasm build is revision 1 of a fresh module; the driver acknowledges it when it writes it.

The session follows the candidate like the other caches: a build works on `forCandidate()`, the compiler adopts it with the candidate,
and a failed or rejected build (the snapshot, a refused publication) puts the previous one back. `HlBackend`, the stateless HashLink
`Backend` the tests use, is a plain build with no session (`HlPlainBuild.assemble`), so those tests run the shipped assembler.

## Where the IR pass order lives

`compiler.ir.pipeline.IrPipeline` holds the order of the whole-program IR passes as two named stage lists. `assembly` runs inside
`IrProgramAssembler.assemble`, from the generated functions and the declaration tables to the finished program (the runtime surface and
the entry function are its `runtime-surface` stage). `target` runs from `FrontendCompilation.run` after the frontend has recorded its
positional and live metadata, from the closed enum tag ABI to the inliner and the frontend verifier. A stage wraps an existing pass as it is;
target differences are the stages a target enables, read from `IrPipelineContext` (the `TargetProfile`, the value-array lane target,
live patching and development metadata), not branches at the call sites. The Wasm backend runs its passes before the module builder
as two stage lists, `WasmBackend.logical` and `WasmBackend.erased`, around the GC model's capture of value-array lane shapes. The
passes that hand state to the module builder (the boundary scalar ABI, closure escapes and adapters, field flattening, the scalar ABI
rewrite, scalar replacement and the lane runtime) run next in the reference model's target layer, `WasmLinearTargetIr` or
`WasmGcTargetIr`, which keeps their decisions; the module builder emits that IR and rewrites none of it.

To add a pass, insert a named stage in the appropriate list. `when` selects the targets or inputs it runs for.
`IrPassMeter` records time and allocations under the stage name. On an assembly stage, `checksPrune` asks
`--check-reuse` to check the early prune after the stage.

## Warm builds: what landed (M0 and M1 of ADR 0003)

What a warm build reuses, its checks and open items are in [`design/WARM_REBUILD_REUSE.md`](design/WARM_REBUILD_REUSE.md);
worker memory is in [`reports/2026-11-compiler-memory.md`](reports/2026-11-compiler-memory.md). This section is the short record.

### Layers of a plain build

A plain build goes from the typed program to IR (`IrGenerator`), then the whole-program IR passes and `IrInliner`, then
verification, then HashLink lowering (`HlLower`), then the writer. Each stage keeps what the next build can reuse:

- **Pipeline shortcut.** When the typed-function IR, the canonical tables and the environment text (target, defines,
  `ProgramFacts.inputState`) equal the last plain build's, the final IR and the module bytes are reused (`reused: ir+module`).
  A miss says why (`--timings`).
- **Per-function verification.** `IrVerifier` reads the rest of the program only through `IrVerifyTable`s. The verifier is a stage on
  the session's database (`IrVerifyStage`) whose memo of a function holds what its check read, so a build verifies the functions that
  changed and the ones whose reads changed.
- **Relocatable lowering.** `HlLower` records, for every function, the requests it made to the symbol tables and the facts it read about
  object types (through `HlLoweringView`, the only way lowering sees another entity). `HlLink.relocate` asks them of the next build's
  tables, so a function whose IR and facts are unchanged is kept as it was lowered, not lowered again; the section writer finds what
  its indices name there (`HlRelocations`) and names it by key. What lowering made of each function is a kind of the session's
  database whose reads are those facts (`HlFunctionQueries.lowered`).
- **Module sections.** The writer writes one section per module (`HlSectionWriter`, HLB 9), and keeps a section whose encoding
  would read the same as the last build's, so an edit re-encodes only the sections it changes.
- **Live patching** uses the same cache with trust instead of replay: append-only tables and stable slots keep a kept function's operands
  valid, so an entry not named in `regenerated` is kept as it is (`HlModuleAssembler.livePatching`).

### What generation reads

- `ProgramFacts.of(typed)`: enum layouts, value classes, class bases, generic owners, equatable and observable facts, interface
  contracts. Derived on every build.
- `IrGenerator` starts from those facts. `withObjects(objects)` supplies the program's object tables for function generation.
  Generated IR is target-independent. The first assembly pass, `IrTargetLowering`, applies the `TargetProfile`
  (HashLink, also used by C, or Wasm).

### Session caches and the commit point

Everything a build owns is one `SessionState`: the modules, the types, the generic specializations, the inline cache, the pipeline
snapshot, the backend with its lowered cache, the reachability cache and the declaration owners. A build works on
`state.copyForCandidate()` and `adoptCandidate` makes that copy the compiler's state; the state it was copied from is the snapshot a
pending publication keeps, so a rejected or retracted build puts it back with one assignment. A failed build leaves the state alone.
`validate` and the REPL run on such a copy and drop it. The verify memo is shared between copies because an acceptance holds only
while its reads do.

### Check mode

`--check-reuse` recomputes what a build reused and fails, naming the function, when the two differ: the shortcut is re-run, every
linked function is compared with a fresh lowering, the final IR is verified in full after the memoized run, and in a live build every kept
function is lowered again (`HlFunctionEquality`: type, slot, registers, opcodes with labels compared one to one, debug data). Functions
frozen on purpose (retired by a signature change, or dropped from the program) are skipped. The full driver suite and `test-hot-reload` pass
with it. It is a test aid, never a fallback.

The performance rules for compiler code are in [DEVELOPMENT.md](DEVELOPMENT.md#performance-rules-for-compiler-code).
