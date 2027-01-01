# Development

## Setup

```sh
./scripts/bootstrap-tools.sh             # pinned tools and submodules, then the native build
./scripts/build-native.sh                # the VM: HashLink with the Haxeon runtime compiled in
./scripts/test.sh --only driver-default  # the test driver: compiler and program cases
```

`scripts/test.sh` with no arguments runs everything CI runs, which is slow. While working on a change, run the suite or the
single test it touches (see Tests) and leave the full run to CI. On Windows, see [Native build](#native-build).

## Writing pages with examples

CI builds the example projects for the guides, the language tour and the migration pages.

- Name a guide `NN-slug.md` in reading order. Name a language or migration page `slug.md`. Put a page's code in
  `examples/<page>/` beside it, using the filename without `.md` as `<page>`. The directory holds one or more Haxeon
  projects, each with a `haxeon.toml`, and any other files needed to follow the page, such as step-by-step edits.
- Every ` ```haxe ` and ` ```toml ` block on the page must appear in a file under `examples/<page>/`, line for line. The
  check ignores the block's common indentation, so a method can be shown without the indentation of its class, and
  trailing spaces. A line that holds only `// ...` (in Haxe) or `# ...` (in TOML) stands for lines left out: the parts
  around it must appear in the same file, in that order.
- A ` ```text title="Output" ` block is what a program prints: it must appear in that project's `expected-output.txt`,
  and the check runs the program and compares what it prints with that file.
- Commands go in ` ```sh ` blocks (` ```powershell ` for Windows only) and other output in ` ```text ` blocks; neither
  is checked against the examples, so keep them to what the reader types and sees.
- For code in another language, label the block with that language, such as `dart`, `csharp` or `go`.
- Published pages link to guides, language pages, migration pages, reference pages and their examples, or to full URLs.
  Keep links to design notes, reports, internals and decision records in repository documentation.
- An app is kept without its runner directories (`linux/` and the others): the check adds them with `haxeon create .`, so
  an example always has the runner the current template writes.

`tests/integration/test-docs-guides.hx` checks snippets and published links, then copies each example project out of the tree
and builds it with the checkout's `haxeon`. It runs a program and compares its output when the project has an
`expected-output.txt`, and opens an app for a few frames (under `xvfb-run` on Linux when it is installed). A guide that
needs more, such as the live edits of [Live editing](guides/02-live-editing.md), gets its own function there. Run it from the
repository root:

```sh
scripts/haxeon tests/integration/test-docs-guides.hx               # check the pages, then build and run every example
scripts/haxeon tests/integration/test-docs-guides.hx --no-build    # check the pages only
```

## Tests

Every suite is one line of `tests/suites.txt`, in the order it runs, with its groups and how it is scheduled (the file's header
documents the format). `scripts/haxeon dev test MODE` runs a mode: `quick`, `wave` (quick and wave), `ci` (what CI runs) or `full`
(all of them, each suite once). Before the first suite it builds the native runtime and resolves the prebuilt tools, once. Every suite
runs even when an earlier one fails, and the exit code is 0 only if all that ran passed. Each suite writes a log to `out/test/<time>-<mode>/`,
next to `summary.txt`.

```sh
./scripts/test.sh                                  # dev test ci; TEST_JOBS sets the jobs (default 16), SKIP_FORMAT_CHECK=1 skips the format check
./scripts/test.sh --only driver-default,wasm-backend
./scripts/test.sh ci --shard checks,packages       # a part of the mode; --exclude-shard leaves parts out, --exclude suites
./scripts/test.sh full --list                      # the suites a mode runs, with their lanes, pools and shards
./scripts/test.sh quick|wave|full --gate           # 4 jobs unless --jobs says otherwise: a report in out/gate (docs/reports/2026-11-test-suite-cost.md section 8)
```

A new suite is a line in `tests/suites.txt`, not a stage in a script. Give it the groups it belongs to; put it in a `lane` or `pool`
only when it shares no files with what runs beside it and does not measure time. CI's jobs divide the `ci` suites by `shard=`: a
suite without one runs in the integration jobs. A test script, `tests/hxml` file or test main that no suite, driver case or workflow
runs fails the `test-registration` suite (`scripts/haxeon dev check-tests`) unless `tests/unregistered.txt` lists it with its reason,
and so does a package's tests project (`packages/NAME/tests`) nothing runs with `haxeon test --project packages/NAME`, or a file in
one that its tests do not reach.

`scripts/test-driver.sh [jobs]` runs the test driver alone, and the options after the job count select cases. The driver's
suites are `compiler`, `programs`, `runtime` and `tooling`; `--test` takes a regular expression over case names:

```sh
scripts/test-driver.sh 16 --suite programs
scripts/test-driver.sh 4 --suite compiler --test ParserRecovery
scripts/test-driver.sh 1 --list
```

It is `haxeon dev test-driver` after a native build. The driver compiles program cases in compile servers built to HashLink
(`HAXEON_COMPILER_SERVER_HL`, which `haxeon dev test-driver` resolves from the tool cache).

Test mains are built into one program and run one after another in a few worker processes (`tests/driver/MainWorkers.hx`), so the
VM loads that program once per worker, not once per main. A worker restores the environment, the working directory and `out`
after each main, and a main that throws, exits, crashes or runs out of time ends its worker, so it fails alone. What a main leaves in
statics stays: when a failure depends on the mains before it, which its message names, `--fresh-mains` runs each in a process of
its own. A main that measures its process is listed in `TestCatalog.freshProcessMains`, with the reason.

Programs compile in compile servers (`cli.CompilerServer`), one after another in each, every compile in a fresh session.
Two options check that a server's history cannot change a build. `--check-reuse` rebuilds each program warm after edits and
compares it with a fresh build of the same text. `--check-isolation` also compiles each program's live build in a server started
for it alone, which must write the same bytes as the shared server, whatever that compiled before; a difference is state a
compile left in the process, which `CompilerStaticsMain` keeps out of compiler statics (lint rule `shared-mutable-static`). The `driver-checked` and
`driver-isolated` suites run them. Program cases build in development mode unless `--release` is given, which makes their plain
builds release builds (`driver-release`), the mode tools ship in. `--release` leaves out the live builds and `--check-isolation` the
plain ones, which the default run covers.

A restart from a query store (ADR 0025) is checked by `tests/integration/test-store-restart.sh` and
`tests/integration/test-edit-replay.py --restart`. Their restarts pass `--shift-store-ids`, which numbers every identity table
(symbols, types, anchors, positions, declaration ids, facts, modules) otherwise than the process that wrote the store. A fresh
process otherwise numbers them as the writer did, which hides an id one process gave that the store holds.

### Performance guard

The `perf-guard` suite (`scripts/perf-guard.py`) builds the compiler from the checkout in release mode and measures that build
compiling a frozen input: the compiler's sources at the revision `input_revision` in `tests/perf/self-compile-baseline.json`
names, extracted with `git archive`, so every checkout is measured on the same program and a change that adds code does not
grow its own input. Only the program is pinned (`src`, and `lib/portable` while the pinned revision has it): the standard library comes from the checkout,
because it ships with the compiler, which names its declarations; a pinned copy breaks with the first change coupling the two. It measures allocated bytes and collections (from the driver's allocation phases), live data at the
phase boundaries (from a heap census taken there in a second run), peak RSS (an outcome of the collection schedule, so gated
loosely), and
main-thread `instructions:u` (and `cycles:u`, printed, never compared) where perf is installed, `perf_event_paranoid` is at most 2
and the machine has hardware counters (some virtual machines have none; the guard tries one count first, and otherwise says why it
skipped the metric). Wall time is printed, never compared. It measures on Linux x86-64 only and passes elsewhere.

Every compile the guard measures, one-shot or in a compile server (self-compile, incremental, edit cost, edit wall, edit
scaling), sends the request `haxeon build` sends for that program: `cli_request` in `scripts/perf-guard.py`, which mirrors
`build.provider.CompilerProvider` and `ReportStyle`, so a per-build cost the CLI's request causes (the inputs report, the
diagnostic directory, the sources listing beside the output) is guarded; `benchmarks/compile-speed/run.py`'s `haxeon-server`
mode sends the same request. It differs from the CLI's only where its docstring says: `--verbosity=detailed`, for the driver
reports the guard reads, and a copy of the checkout's standard library under the guard's directory, so paths have the same
length from any checkout. The frozen input is one package in release mode, the generated program the package its manifest
names in development mode. A change to the CLI's request goes into `cli_request` in the same commit, with the baselines it moves
raised.

It then measures incremental builds, which the one-shot compile never exercises: the same build's compile server, whose session
keeps its state, on a copy of the frozen input, through a cold build, two no-op rebuilds, a body-only edit of the entry module made
and taken back six times, and an optional argument added to `InternalError`'s constructor, which most modules call. For each it
gates allocated bytes and the functions retyped, artifacts invalidated and functions regenerated (the `HAXEON_EXPLAIN_INVALIDATION`
counts); wall is printed. A heap census at the end of every build gives the session's live data after the last body edit and its
growth over the last two, which stays near zero unless the session keeps something from every build. A second session of the
server, without those reports, gates what an edit costs: main-thread `instructions:u` of a no-op rebuild (the floor every build
pays), of the body edit, of a comment line added inside a method, of an added call of a function already reached and of the signature edit, from `perf stat --per-thread` attached to the server around each build, each
build starting once the server has settled from the one before and its count ending once the build's answer has (skipped where
perf is not available). The server collects after every build, off the edit's path, and starts that collection only when the
client closes the connection (`CompilerServer.awaitRequesterClose`); the guard stops counting before it closes, so no part of
that collection is counted. When the count ended with the connection, the share of the collection it took in followed how soon
perf stopped, and moved the no-op by about a percent from one run to the next. The collections inside
a body edit and their milliseconds (`body_edit_collections`, `body_edit_collection_ms`, means of three, from the runtime's
collection count and mark time), which the instructions leave out; per build it prints wall and the server's peak resident set.
A third session prints edit wall on the server built ahead of time, with the collector marking on its threads as a user's does,
never compared. The guard builds `haxeon-aot` for it and for the small project's aot mode when it is not current
(`haxeon dev aot`), and removes it again at the end, so a checkout that had none current is left without one.

The frozen input has one size, so it cannot tell a body edit's cost that follows what changed from one that follows the program.
The edit-scaling session can: the same server in development mode (what `haxeon build` asks for, with the IR verifier) on the
compile-speed benchmark's generated program (`benchmarks/compile-speed/gen.py`, `SCALING_UNITS`: 300 and 1,200 units), its body
edit (`--edit body:1`, one function's body in the middle unit) made and taken back three times at each size. It gates the median
body edit's main-thread instructions at each size (`generated_300_body_edit_instructions`, `generated_1200_body_edit_instructions`)
and the slope between them, the instructions each unit more adds (`generated_body_edit_per_unit_instructions`, a primary metric):
the edit retypes and regenerates the same few functions at every size, so the slope is the per-build work over the whole program,
which a change that makes a whole-program floor follow what changed lowers. At 1,200 units the session also makes the generator's
signature edit (`--edit signature:1`, a field added to the declaration every unit uses) and gates the bytes that edit and the
cold build allocate (`generated_1200_signature_edit_allocated_bytes`, `generated_1200_cold_allocated_bytes`): the edit builds
every unit again with no collection on the way, so what it allocates is what the server grows by while it answers, the memory the
compile-speed benchmark reports for an edit. The program is the checkout's generator's, which is deterministic, with the
checkout's standard library; a change to what the generator writes for Haxe re-records these metrics in its commit. The session
is skipped where perf is not available. This part adds about three minutes, and a stale `haxeon-aot`
its build.

`--quick` runs only that second session, without its signature edit, and the edit-scaling session: the cold build, the no-ops
and the three body edits, compared on the same metrics and tolerances (the no-op and body-edit instructions, the body edit's
collections), and the slope and the two allocation metrics. It takes a few minutes, and is the check for a change to the IR, the backends or the typer between
full runs.

The small-project part runs the CLI as a user does: a cold `haxeon build` and `haxeon check` of `tests/perf/small-project`, from
no compile server running to the server's exit, so the CLI's start, the server's start and the compile all count. It gates the
instructions of every process the command starts and the bytes the server allocated for the request; the CLI's wall is printed.
The live part runs `haxeon run --watch` as a user does, on `tests/perf/live-project` (three files) and on the app template
(`haxeon create`, a window on haxeon-ui, run under `xvfb-run`; skipped without it), with the server and CLI a user's edits run on:
`haxeon-aot` (built when it is not current), which names the metrics (`aot_`). Each edit is timed from its save to the
running app's `patch-applied` event (the watch-events file), and split into the watch's settle, the CLI's work before the request,
the compile up to the published patch, the host's pickup and the runtime's apply. It gates the median body edit and the signature
edit with a wide tolerance (wall varies with load; it catches a wait added on the path), the functions each patch carries, and, from
a second session in which each build's request is followed by a heap census (`HAXEON_PEAK_CENSUS=request-done`, pages only), the
server's live data after the edits, what it keeps from one edit to the next, and its growth over them. The census counts the bytes of the live blocks, which repeat to its 0.1 MB step from run
to run and machine to machine, so they are gated tightly; the pages the collector keeps mapped move with fragmentation and the
machine, and are printed beside them, not compared. `--live-owners` runs that session with the full census and prints the live
data by owner after its last edit, to tell what a regression kept.

The ui app measures the compiler, not the UI library: it is made and built from a frozen input, the app template, the packages it
compiles (haxeon-ui and the packages it depends on by path, NativeKit's bindings among them) and NativeKit, at the revision
`ui_input_revision` in `tests/perf/live-baseline.json` names, extracted with `git archive` into `/var/tmp/haxeon-perf-guard/*/live/ui-input-*` (a path of the same length for any checkout)
with the submodules in them at the commits that revision pins (taken from the checkout's clones, a missing commit fetched alone).
The guard writes the template's files as `haxeon create` does, names the frozen packages as the checkout's registry does (`ui`,
`platform`, ...), and points the project's `ui` dependency at the frozen copy with `[patch.haxeon]`, so the packages' native
libraries are built from the frozen sources too and match the frozen bindings. Only the standard library is the checkout's: the
compiler is built with it. A change to `packages/` or `templates/` therefore leaves the ui metrics where they were. The first run on a revision builds the app's native libraries, which takes minutes; later runs
keep them (`live/ui-app` beside it), and configure them again after a configure that failed. The submodules are read from
the checkout's clones, which `bootstrap-tools.sh` does not fetch; in a fresh worktree, before the guard:

```sh
git submodule update --init --recursive vendor/nativekit packages/ui
./scripts/build-native.sh
```

Move `ui_input_revision` deliberately, to measure a newer UI library (or when the frozen one no longer builds with the compiler),
with `--repin` (below), in a commit of its own. The first run after the move extracts the new input and rebuilds the native
libraries.
`--only=self-compile`, `--only=incremental`, `--only=small-project`, `--only=live`, `--only=lsp` or `--only=codegen` runs one part.

The `lsp` part (`tests/perf/lsp-baseline.json`) drives `editor.lsp.LspMain` directly over stdio JSON-RPC against three deterministic multi-file workspaces: a 25-file `.hx` project (`tests/perf/small-project` plus 20 cross-referencing inventory modules, `--no-server`), a zero-compiler `.hxon` workspace (schema, 10 imported catalogs with 200 `#wall-*` blocks, and 5 plan files, `--no-server`), and a simultaneous `LspMain` + `haxeon check` check-session delegation benchmark on the frozen `app` + `haxeon-ui` workspace (`ui_input_revision` in `tests/perf/live-baseline.json`, 576 modules, using an isolated `HAXEON_COMPILER_SESSION_DIR` and verifying zero local-compiler fallback analyses, zero session thrashing, and `reusing compiler session` hits). For each workload it runs a timed session (cold open/check, warm median `didChange` → diagnostics, hover, completion, definition/formatting, interleaved warm `haxeon check` wall/allocations, and peak/steady RSS) and a heap-census session (`HAXEON_PEAK_CENSUS=lsp-analyze-done` / `lsp-hxon-pull-done` / `request-done`, pages only) that gates deterministic live heap bytes and per-edit live growth.

The `codegen` part (`tests/perf/codegen-baseline.json`) compiles five strict-null-safe Haxeon workloads under `tests/perf/codegen/` (`numeric`, `trees`, `dispatch`, `closures`, `collections`) in release mode with `--ir-census` for both HashLink (`--target=hl`) and Wasm-GC (`--target=wasm-gc`) from an isolated relative-path work directory so serialized bytecode sizes and census counts are bit-for-bit deterministic across checkouts and CI runners. It gates HL bytecode bytes, total opcodes and registers, largest function bytes/registers, zero-tolerance dynamic/boxing (`ToDyn`, `SafeCast`, `DynGet`) and closure (`StaticClosure`, `InstanceClosure`, `CallClosure`) opcode counts, total calls, Wasm-GC bytecode bytes, largest function bytes and max locals, and executes every HL binary to verify its exact deterministic checksum and gate exact single-threaded runtime allocations and allocated bytes (`std.memory.Collector`). Local median runtime (`_runtime_ms`) is guarded locally and excused under `--machine-independent` in CI.

The `edit-replay-short` suite (`wave`)
replays the last two commits that change `src/compiler` as warm builds in one server, each checked against a fresh build;
`edit-replay` (`ci`) replays four. In a shallow clone each fetches the history it needs.

Every metric fails the run beyond its tolerance, but the primary ones are what the compiler is optimized for, in this order:
edit latency in the compile server (the no-op floor, the body edit, the signature edit), startup (the small project's cold build and check), and the server's live data, weighted
above the one-shot peak. They are marked `*` and summed up in the first line of the summary the run ends with. The cold
self-compile (instructions, wall, peak, allocation, live data) and the incremental allocation and function counts are regression
guards.

Each metric is compared with `tests/perf/self-compile-baseline.json`, `tests/perf/incremental-baseline.json`, `tests/perf/small-project-baseline.json`, `tests/perf/live-baseline.json`,
`tests/perf/lsp-baseline.json` or `tests/perf/codegen-baseline.json`, which hold its value and tolerance and why the tolerance is what it is. Above the tolerance the suite fails; below it the suite
passes and asks for the baseline to be updated, so a gain is locked in. A baseline never moves up by itself: `--update` writes only the metrics that improved beyond their tolerance, so a metric that
got worse within it stays where it was and a series of updates cannot ratchet it up. A cost taken on purpose (a feature that costs memory) is raised by name, with its reason, which the baseline keeps
beside the value (`raise_reason`) until the metric improves again. The frozen inputs move together, when a language rule rejects their old sources, the standard library drops an API they use, or to
follow the compiler's growth: `scripts/perf-guard.py --repin=REV=REASON` sets both `input_revision` and `ui_input_revision` to REV, which must be on origin/main (an unpushed commit changes on a
rebase), runs every part, and writes each metric measured on the inputs that moved beyond its tolerance either way, a higher one with the move and REASON as its `raise_reason`; one that moved within
its tolerance stays, so a move cannot ratchet the baseline. The other metrics compare as on any run. A REV whose inputs do not type-check leaves the baselines as they were. Commit the baselines on
their own. The push hook catches the first case before it lands: a push that changes the compiler's sources or the standard library type-checks both frozen inputs with the pushed compiler
(`scripts/perf-guard.py --check-inputs`, about half a minute), and fails when they no longer type-check; a tree without a native build skips this, and `compiler-guards` runs the same check first. The
inputs compile with the checkout's standard library, never their own: it changes together with the compiler, which rejects an older copy. Land the sources' migration first and repin to it, or push the
rule with `SKIP_PERF_INPUTS=1` and repin to it at once. CI runs the guard on every push to main (`compiler-guards`); a push that changes the compiler, the standard library or the runtime fails in the
hook while that workflow's latest finished run on main is red (`scripts/main-guards.sh`, through `gh`), naming the failing metrics, so the next push meets a failure instead of adding to it: fix it or
find its owner, and push the fix, or a change it cannot concern, with `SKIP_MAIN_GUARDS=1`. A run is red only when one of its jobs failed: runs still queued, and runs that ended because a job never
got a machine, are passed over for the run before them. The same holds for CI's NativeKit packages workflow, which builds every package with the compiler and runs the web showcase's visual suite: such
a push, and one that changes `packages/`, fails while it is red. A build's instructions and memory follow the length of the paths it sees, so the guard writes the programs it measures and the trees
they compile under `/var/tmp/haxeon-perf-guard/` and a digest of its output directory, whose path has the same length from every checkout; its logs stay in the output directory. The live part's trees
are still in the output directory: compare it across checkouts with `HAXEON_SUITE_OUT` set to directories whose paths are as long as each other. The same compiler on the same input allocates the same
blocks, in the same order, from one run to the next: the server allocates nothing while a build runs, timings stay numbers until a report prints them, and the runtime's shared one-character strings
live outside the heap. One variation is left: the collector scans thread stacks conservatively, and stale words there keep a few blocks more or fewer from run to run, which can move a later collection
by a few allocations. A compile server's heap after the cold build has two states, about 30 MB of resident pages apart, decided by whether one of the cold build's collections lands just before or just
after a phase drops a large structure, so that shift, or a change that moves allocations, can tip it. The no-op, whose allocations fill the gaps that heap leaves, costs about a percent more in the
denser state; the edit-cost lines print the peak, which tells the two apart. Measure from a quiet Linux x86-64 machine, and commit the baseline with the change:

```sh
python3 scripts/perf-guard.py                                   # measure and compare
python3 scripts/perf-guard.py --quick                           # the edit-cost session alone, a few minutes
python3 scripts/perf-guard.py --update                          # also write the metrics that improved; tolerances are kept
python3 scripts/perf-guard.py --raise=server_live_bytes=REASON  # also write this higher value, with why
```

The incremental edits are anchored on a line of `CompilerMain.main` and on `InternalError`'s constructor (`BODY_EDIT` and
`SIGNATURE_EDIT` in the script); a change that removes an anchor makes the suite say so, and picks another of the same kind.

Say in the commit message what moved and why. A tolerance is changed by editing the file, with its `why`.

### The compiler guards in CI

`.github/workflows/compiler-guards.yml` runs the perf guard and the edit replay on a push to main or a pull request that changes
what the compiler is built from or measured with: `src/compiler`, `src/build`, `src/project`, `src/cli`, `lib`,
`stdlib`, the `vendor/hashlink` pin, `tests/perf`, the generic-edit benchmark, guard scripts and workflow.
ci.yml's platform jobs skip these guards (`SKIP_COMPILER_GUARDS=1`): they need history a shallow clone lacks and perf
allowed to count, and those jobs are long already.
Each guard is a job of its own on `ubuntu-24.04`; the two run side by side, about ten minutes each with the runner's setup.

- **perf guard** checks generic edit counts, then runs `scripts/perf-guard.py --machine-independent`, every part. A runner is not the machine the baselines were
  measured on, so the run fails only on the metrics any machine measures alike: allocated bytes, collections, live bytes, peak
  RSS, and the functions retyped, invalidated and regenerated and those a patch carries. Instructions and times (the live edits'
  walls, the body edit's collection milliseconds) are compared and printed, and a regression among them is listed but never
  fails the run. The job installs perf and lowers `perf_event_paranoid`, but whether the runner counts instructions varies from
  one run to the next: some hosted runners' virtual machines expose hardware counters (Intel Xeon ones have), others none (AMD
  EPYC ones), and where they count, the counts are another CPU's, several percent off the baselines' either way. The run's page
  shows the verdict lines, the machine-dependent metrics that went past their tolerance, and which instructions were skipped
  and why; the logs under `out/perf-guard` are uploaded when it fails.
- **edit replay** runs `tests/integration/test-edit-replay.py 16`: four times the local `edit-replay` suite's slice of history,
  checked out with `fetch-depth: 300` (the script deepens the clone when that falls short). It also runs
  `tests/integration/test-store-restart.sh` and replays eight edits with `--restart`, then the same ones with `--restart --unchecked`, as a
  user's restarted builds are: the reuse checks load every declaration, which hides what a build that loads few gets wrong.

A failure reproduces on a Linux x86-64 checkout at the same commit:

```sh
python3 scripts/perf-guard.py --machine-independent     # what CI ran; without the option the instructions and times fail too
python3 scripts/perf-guard.py --only=incremental        # one part, when the failing metric is there
python3 scripts/perf-guard.py --only=lsp                # LSP .hx and .hxon latency, RSS and live-heap guard
python3 scripts/perf-guard.py --only=codegen            # generated-code HL & Wasm-GC census, allocations and runtime guard
python3 tests/integration/test-edit-replay.py 16        # the same edits; its logs are in out/edit-replay
bash tests/integration/test-store-restart.sh
python3 tests/integration/test-edit-replay.py --restart 8
python3 tests/integration/test-edit-replay.py --restart --unchecked 8   # as a user builds: what the checks make a build read is skipped
```

The metrics that fail the job came out the same on Intel and AMD runners. A local checkout measures them a little differently
(its paths and environment are not the runner's, and the census's live bytes can move by a few percent on a loaded machine), so
a failure is confirmed locally against the commit before the change rather than against the runner's numbers. A cost taken on
purpose is recorded the same way as locally: measure on the baselines' machine and commit the baseline with the change,
`--raise=METRIC=REASON` for each metric that went up (`--machine-independent` refuses `--update` and `--raise`, since a runner's
numbers are not the baselines'). An instruction regression the job lists is checked on the baselines' machine before anything is
raised.

### The same commands on every platform

Setup is two CMake invocations, wrapped by a script per shell. Everything after that is the `haxeon` command, spelled the
same everywhere. It is a native executable the build puts beside `hl`: the same VM, running the CLI's bytecode, which the
build compiles with the checked-in compiler (`bootstrap/compiler.hl`) and publishes next to it (`native/haxeon_main.c`). It belongs to the SDK the build stages in
`out/sdk`, which it names in `HAXEON_SDK` and whose manifest names the checkout as its `source` (`project.Sdk`), and needs
no library path, so its directory can go on `PATH`.

`scripts/haxeon` (Unix) and `scripts\haxeon` (`haxeon.cmd`, `haxeon.ps1`; Windows) run it after bringing it and the CLI's
bytecode up to date with `cmake --build <build> --target haxeon-command`, so an edit to the CLI is in the next command. That
check costs about a tenth of a second; `HAXEON_NATIVE_READY=1` skips it, as the suite runner does after its own native build.

| Step | Command | Unix wrapper | Windows wrapper |
|---|---|---|---|
| Pinned tools and submodules | `cmake -P cmake/Bootstrap.cmake` | `scripts/bootstrap-tools.sh` | `scripts/setup.ps1` |
| The VM, first build | `cmake --preset P`, `cmake --build --preset P` | `scripts/build-native.sh` | `scripts/build-native.ps1` |
| The VM, rebuilt | `haxeon dev native [preset]` | | |
| Test suites | `haxeon dev test MODE` | `scripts/test.sh [MODE]` | |
| Test driver | `haxeon dev test-driver [jobs] [options]` | `scripts/test-driver.sh` | |
| Refresh or check the checked-in compiler | `haxeon dev bootstrap [--self]` | `scripts/bootstrap-compiler.sh` | |
| Format | `haxeon dev format [--check]` | | |
| Run an entry point of this checkout (benchmarks, probes) | `haxeon dev run [--cp DIR]... MAIN [arguments]` | | |
| Toolchain report | `haxeon doctor` | | |

The Unix wrappers pass their arguments on; `test.sh` and `test-driver.sh` build the native runtime first.
`bootstrap-compiler.sh` runs the bootstrap without the CLI, so it works before the CLI can be built, once `build-native.sh` has made the VM. `haxeon dev test` runs its
suites through Bash, so it needs a Unix shell.

`cli.dev.BuildMain` is the entry point underneath `dev test-driver` and `dev bootstrap`; `haxeon dev run cli.dev.BuildMain
native|bootstrap|test|doctor` runs it by hand. Its `doctor` checks for git, cmake, ninja and the checked-in compiler.

## Scripts

A command of this tree is a `haxeon` command (`haxeon dev ...`, `haxeon lsp`, `haxeon ffi ...`), a check is a suite of
`tests/suites.txt`, a benchmark lives under `benchmarks/` with its driver, and a build step is CMake. `scripts/` keeps what
none of those can be, and no alias for any of them:

- what runs before `haxeon` exists: `bootstrap-tools.sh`/`setup.ps1`, `build-native.sh`/`.ps1`, `bootstrap-compiler.sh`
  (the checked-in compiler, refreshed from itself); the pinned libffi is built by `cmake/libffi.cmake`, which
  `cmake/Bootstrap.cmake` includes;
- the launcher of the checkout's CLI, `haxeon` (`haxeon.cmd`, `haxeon.ps1`), which rebuilds the CLI first; `hashlink-path.sh`;
  `android-env.sh`, sourced to put the Android tools on `PATH`. The VM and the profiler need no launcher: they are
  `out/sdk/bin/hl` and `out/sdk/bin/hlprof-live`;
- the test entry points: `test.sh`, `test-driver.sh`, `check-self-hosting.hx`, `perf-guard.py`, `smoke-test-release.hx` (a Haxeon script),
  `hooks/pre-push`, and `lib/`, which test scripts source;
- `analysis/`, the tools that profile a run or read what it wrote: `profile-aot.py`, `peak-timeline.py`,
  `gc-measure-report.py`, `gc-lifetime-report.py`, `check-pftrace.py`, `hlprof-report.py`, `hlprof-spans.py`,
  `report-binary-size.py`;
- `generators/`, the table and fixture generators: `generate-float-text-tables.py` (the checked-in power-of-ten tables, Haxe
  and C), `unicode-tables.py` (Unicode tables and grapheme cases) and `regex-re2-cases.py` (RE2 regex cases);
- `compiler-class-paths.sh` for tools outside the tree.

New scripts for this tree are Haxe, run by `haxeon` ([CLI scripts](reference/cli/build-run.md#scripthx)): `scripts/check-self-hosting.hx`
and `tests/integration/test-script.hx` are examples. They run the same on every platform, which the Bash scripts
in `scripts/` and `tests/integration/` do not; those are ported as they are touched.

## Formatting

Haxe sources are formatted by `haxeon fmt` ([Formatter](reference/cli/test-quality.md#fmt)), with imports sorted by `haxeon lint`. This tree has no
`format` setting, so it uses the standard style: tabs and 120 columns. `--check` covers every `.hx` file outside vendored code; a
test file whose lines are part of the test carries `@formatter:off` at the end of its first line.

```sh
scripts/haxeon dev format                        # the whole tree
scripts/haxeon dev format --check
scripts/haxeon dev format --changed              # only files that differ from the merge base with origin/main
scripts/haxeon dev format --check --range A..B   # only files the commits in A..B change
scripts/haxeon fmt --check FILE...               # exactly these files
```

`git config core.hooksPath scripts/hooks` turns on a pre-push hook that runs that check over the commits a push sends, so a
push CI's format check would fail is refused before it leaves (`git push --no-verify` skips it). It also runs the self-build
when the compiler's sources change, and, when a package's or the standard library's Haxe files change,
`tests/integration/test-package-modules.sh`, which type-checks every module of each with `haxeon doc`, so a module that no test,
example or page compiles cannot break unseen.

## Bootstrapping and self-hosting

Haxeon is the only compiler of its own sources ([ADR 0006](adr/0006-haxeon-only-compiler-source.md)). A checkout needs a C
toolchain, CMake and Git, and no `haxe`:

```text
bootstrap/compiler.hl (checked in)          the seed, stage 0, run on the checkout's VM
        ├── CMake: haxeon-cli.hl            the CLI
        ├── CMake: the compile server       what a build runs in
        ├── haxeon dev tool-path MAIN       the compiler, BuildMain, TestDriver and every other tool
        └── stage 1 ── stage 2 ── stage 3   the self-hosting check: stages 2 and 3 are the same bytes
haxeon dev aot                              the CLI and the compiler through C, built by the above
```

`haxeon dev aot --entry=NAME --output=PATH` compiles any other program ahead of time the same way, without a project
(`cli.dev.AotProgram`).

### What `src/` may use

`src/` and the tests may use anything the checked-in compiler compiles: `struct`, `Arena`, `BytesView`,
`StringView`, `@:noGc`, `std.*`. `#if haxeon` is always true there, so a fork for stock Haxe is dead code to delete when you touch
it: no module of `src/` (0 of them) is built by stock Haxe, for any target. Two limits remain:

- **The seed compiles it.** A feature added to the compiler can be used in the compiler's sources only once
  `bootstrap/compiler.hl` has it, so refresh the seed (`haxeon dev bootstrap`) first. The `bootstrap-loads` suite fails otherwise.
- **`compiler.*` and `build.*` import no package** of `build.CompilerSources.PACKAGES`: the bootstrap builds without them.

The debugger of the VS Code extension is part of `src/` too (`editor/debug/`, `haxeon debug-adapter`), so it links module sections
with the compiler's own `HlStaticLink`.

There is one standard library, `stdlib/std`, for the compiler and for programs: what the compiler needs and any program could use goes
there, with its tests in `tests/programs`, and what only the compiler needs goes in `compiler.core`.

### Where stock Haxe is still used

To compare with it, and to build tools from `vendor/`. It is not installed by default:

```sh
cmake -DHAXEON_BOOTSTRAP_STEP=haxe -P cmake/Bootstrap.cmake     # .tools/haxe
```

| Use | Why it stays |
|---|---|
| `differential-tests`, `haxe-command-line` | A program gives the same result under both compilers. |
| `jit-catch-registers`, `packages/gpu/tools/test-shader-build.sh` | The VM runs stock Haxe's bytecode; stock Haxe reads generated records. |
| `benchmarks/cross-lang`, `benchmarks/compile-speed`, `benchmarks/lsp-speed` | Stock Haxe is one of the measured languages. |
| `haxeon heap inspect` | Builds HashLink's own `hlmem` from `vendor/`. |

A CI job that runs one of them passes `haxe: true` to `.github/actions/setup-host`; no other job installs it.

### Checks and refreshing the seed

Run these from the checkout root:

- `tests/integration/test-type-check-all.sh` (suite `type-check-all`, in CI and in the pre-push hook) type-checks every module of
  `src/` and every `tests/compiler` main in one pass of a few seconds, whether or not an entry point reaches it.
- `haxeon scripts/check-self-hosting.hx` is the check to run after a compiler change, and CI runs it. The seed comes from
  `haxeon dev tool-path compiler.driver.CompilerMain`: the checked-in compiler builds it from the sources.
  Each stage builds the next. Stages 2 and 3 must have identical bytecode and `.functions` files. The check also
  builds tool entry points and exercises the program suite with the self-hosted compile server.
- `scripts/bootstrap-compiler.sh` and `haxeon dev bootstrap` refresh the checked-in compiler. Both run
  `cmake/haxeon-bootstrap.cmake`, which starts from the stage0 compiler (`cmake/haxeon-stage0.cmake`), compares successive builds
  (up to eight stages) and updates `bootstrap/compiler.hl`, `bootstrap/compiler.hl.functions` and `bootstrap/stage0.txt` once
  two agree byte for byte. The command builds the VM alone (`haxeon-vm`) first; the script needs the VM built, and not the CLI,
  so it is the one that works when the checked-in compiler cannot build the CLI. `--seed=PATH` then starts it from another compiler.
- `tests/integration/test-bootstrap-loads.sh` (suite `bootstrap-loads`, in CI, and in the pre-push hook for a push that changes
  `src/`, `stdlib/`, `native/` or `vendor/hashlink`) checks that the checked-in compiler still loads, compiles a
  program that runs, and builds the compiler from the sources into one that does too. The change that breaks it refreshes it.
- With `--self` either one builds just once and compares both output files to the compiler that made them, without refreshing
  anything.

Both bootstrap modes compile the same sorted manifest of every `.hx` file under `src/`, `lib/` and `stdlib/`.

Both plain and live HashLink builds write HLB 9, one section per module. The fork's loader links the sections
(`vendor/hashlink/src/link.c`, [MODULE_SECTIONS.md](design/MODULE_SECTIONS.md)); stock HashLink does not read them.
Use the checkout's VM for `bootstrap/compiler.hl` and the tools below.

## Prebuilt tools: `haxeon dev tool-path`

Scripts in this tree do not build their own copy of the compiler or another entry point. They ask for it by main class and get a cached
HashLink build:

```sh
compiler=$(scripts/haxeon dev tool-path compiler.driver.CompilerMain) # the compiler CLI
main=$(scripts/haxeon dev tool-path compiler.driver.SimpleMain) # the compiler entry the driver uses
probe=$(scripts/haxeon dev tool-path --cp tests/runtime GcCensusMain)
```

Haxeon builds them in release mode, run as the checked-in compiler (`bootstrap/compiler.hl`). That compiler is pinned, so an edit
to the sources rebuilds only the tools, not first the compiler that builds them; the `bootstrap-loads` check keeps it able to build
the current sources, and `haxeon dev bootstrap` refreshes it.

Builds live in `out/tools/<main>-<key>.hl`. The key hashes `common.hxml`, every file under its class paths and any `--cp` directories,
the compiler that builds it with its standard library, and the `--define` values, so an unchanged tree reuses the last build and any
edit gets a new one. stdout is only the path; build diagnostics go to stderr. The newest three builds of each main are kept, and older ones
are removed once they are an hour old. Run a build with the checkout's VM; the runtime is part of it.

`HAXEON_MAIN_HL`, `HAXEON_COMPILER_HL`, `HAXEON_COMPILER_SERVER_HL` (the compile server the test driver compiles program cases in)
and `HAXEON_BUILD_HL` remain as pins: when set, a script uses that exact build instead
(a frozen control compiler, for example). `haxeon dev test` resolves the tools once and exports them, so every suite of one run uses
the same builds even if the sources change while it runs.

`bootstrap/compiler.hl` is not one of these builds; see the section above.

## Building the compiler's sources from outside (the contract)

The class paths of the compiler are listed once, in `common.hxml` (`src`). Anything that builds or runs these
sources, in this repository or in another one (the editor's project-module builds do), builds them with this checkout's Haxeon and adds
only its own class paths. Stock Haxe does not compile them:

```sh
<haxeon root>/scripts/haxeon dev tool-path --cp <tool sources> <Tool>   # prints the cached build's path
<haxeon root>/scripts/haxeon dev run --cp <tool sources> <Tool> [arguments]
```

Do not list `src` (or any other directory of this tree) by hand: a source that moves to a directory `common.hxml` does not list breaks
every external tool, and a hand-written list goes stale without anyone noticing. A tool that caches its
build by hashing sources must hash the directories `common.hxml` names, not a fixed pair. `tests/integration/test-external-tool-build.sh`
builds and runs a small external tool this way and is part of the wave gate.

## Native build

Haxeon uses CMake for its cross-platform native build and Ninja as the default
backend. The VM is one file, `hl`: HashLink from the pinned `vendor/hashlink`
submodule with libhl and the Haxeon runtime (`native/runtime`, one translation unit per file over
`runtime/runtime.h`, listed by `native/runtime.cmake`) compiled in. It
needs no library path, and it exports the VM's API to the libraries it loads, so
those link nothing of HashLink's. It is placed in the `bin` of the checkout's
SDK, `out/sdk/bin` ([SDK_LAYOUT.md](design/SDK_LAYOUT.md); another preset's
build stages its own in `out/cmake/<preset>/sdk/bin`, and
`scripts/hashlink-path.sh` prints the directory), with `haxeon`, the CLI's
bytecode `haxeon-cli.hl` and `hlprof-live`. The SDK's `lib/<target>`
(`scripts/hashlink-path.sh --lib-dir`, `build.HashLinkPath.libraryDirectory`)
holds `libhl.a` (`hl.lib` with MSVC), the same VM without `main.c`, which C test
programs that host the VM themselves link, and the profiler's function hooks.

The build links the programs in `hashlink-staging` and publishes them by rename
(`cmake/haxeon-replace.cmake`), never writing over the file in place. A process
running the VM, the CLI or the test driver among them, keeps the file it started
from, so `haxeon dev native` can rebuild the VM it runs on. On Windows, which does
not let a running program be replaced, the old file is renamed aside first and
deleted by a later build.

The `release` preset owns those shared tool paths. The Debug preset, `dev`, writes its VM
under `out/cmake/dev` so a development build cannot replace
the optimized VM used by profiler captures and normal project commands.

```sh
cmake --preset release
cmake --build --preset release
```

`scripts/build-native.sh` runs those two commands, and `cli.dev.BuildMain native [preset]` runs the same build without Bash.

On a fresh Windows checkout, run `scripts/setup.ps1` from a Visual Studio
developer shell. It installs the pinned tools and selects the `windows-msvc`
preset. The CI job also builds and tests `windows-msvc-debug`, which uses the
matching MSVC Debug CRT. Later native-only builds can use
`scripts/build-native.ps1`. Unix environments may use
`scripts/bootstrap-tools.sh` followed by
`scripts/build-native.sh`; macOS CI covers both Intel and Apple Silicon, with
the latter using HashLink's AArch64 JIT. The `macos-arm64` preset can also be
used for an explicit arm64 build on Darwin. Set `HAXEON_CMAKE_PRESET` to
override the wrapper's default preset.

Pinned tool versions, archive checksums, extraction, and submodule setup are
defined once in `cmake/Bootstrap.cmake`. The platform setup scripts are thin
launchers for that shared bootstrap rather than separate installers.

`scripts/haxeon dev aot` builds the CLI and the compiler ahead of time beside the VM,
which the CLI runs while it is built from the current sources; after a compiler
edit, builds say once that it is stale and `haxeon doctor` reports it (below).

## Releases

What a release archive holds and how a user installs it is in [RELEASES.md](reference/RELEASES.md). This section is how
one is made, and how the CLI finds what it runs.

### How the CLI finds its SDK and its compiler

`bin/haxeon` (`native/haxeon_main.c`) finds its own path (`/proc/self/exe`, `_NSGetExecutablePath` or
`GetModuleFileNameW`, symbolic links resolved). The directory above `bin` is its SDK (docs/design/SDK_LAYOUT.md), which
must hold `haxeon-sdk.toml`: the launcher names it in `HAXEON_SDK`, and the CLI finds everything else from it and its
manifest (`project.Sdk`): `bin` is the VM's directory (`build.HashLinkPath`), `bin/haxeon-cli.hl` is the CLI, and the
manifest's `[roots]` name the standard library, the templates and the registry. A checkout's `out/sdk/bin/haxeon` is found
the same way; its manifest's `source` names the checkout, whose tools and sources the commands that need them read there
(`Sdk.requireSource`). A release's manifest has no `source`: that is what makes the directory a release. A
release's archive directory is laid out as a checkout's `out/sdk`.

The CLI prefers a current executable, then current shipped bytecode on the VM (`build.AotCompiler.program`).
In a checkout, `build.execution.CompilerClient` can also reuse a prebuilt worker or build missing bytecode
from source with `bootstrap/compiler.hl`.
A checkout matches the stamps against the digest of its `src/` and `stdlib/`. A release
ships no compiler sources, as its compiler cannot change: it matches them against the digest its manifest records
(`compiler-sources`).

Every program a checkout builds from the compiler's sources when a command needs it is prebuilt in a release, beside the
VM with its stamp (`AotCompiler.shipped`): the compiler and the tools that carry it (`haxeon lsp`, the typed rules of
`haxeon lint`, `haxeon ffi`), and the live development hosts (`cli.live.LiveHost`). A release keeps the shared trees of
native packages' CMake builds, which a checkout keeps in `out/native-cache`, under the user's cache
(`~/.haxeon/cache/native`). Android builds need the checkout's `native/android/` host and its SDK under `.tools` until their
runner lands in the SDK (`platforms/android`, docs/design/SDK_LAYOUT.md).

### Making one

From a checkout with the native build done (`scripts/build-native.sh`, or `scripts/setup.ps1` on Windows):

```sh
scripts/haxeon dev aot                         # optional: the CLI and compiler built ahead of time, included when current
scripts/haxeon dev package [--version=V] [--output=DIR] [--no-archive] [--no-stdlib-cache]
scripts/haxeon scripts/smoke-test-release.hx out/release/haxeon-V-PLATFORM.tar.gz --aot   # --no-aot without it
```

`haxeon dev package` (`cli.dev.ReleasePackage`) stages the directory in `out/release` in three steps. It installs the
checkout's `out/sdk` as the native build staged it (the `haxeon-sdk` target and the VM's directory in CMakeLists.txt, the one
definition of the layout), without its manifest and live registry; it materializes the roots that manifest names (the standard
library, the templates, and the registry with each package published, its path dependencies on the others as version
ranges, its submodules' files in it and its `publish.exclude` left out); and it adds what only a release has: the programs
built from the compiler's sources (`cli.CompilerExecutable` through the self-hosted tool cache and both live
hosts via `cli.LiveHostBuild`), each stamped with the sources' digest, a pre-warmed
read-only stdlib base build cache (`build-cache/`, via `cli.dev.StdlibStoreBuild`, unless `--no-stdlib-cache`), LICENSE,
NOTICE and README.md, and the manifest recording that digest. It checks that the sources still have that digest, and
archives the directory with `cmake -E tar`. The compiler's sources are not shipped. It changes nothing in the checkout's
VM directory. A stale `haxeon-aot` is an error, since the release would never run it: rebuild it or remove it. The
version defaults to the CLI's (`project.PackageCompatibility.CURRENT_HAXEON`).

`scripts/smoke-test-release.hx`, a Haxeon script the checkout's `haxeon` runs, unpacks the archive outside the checkout with a home directory of its own, so every cache
starts cold, and runs `--version`, `doctor`, `init` + `build` + `run` + `check` of a new project and a script, a typed lint
rule, `haxeon ffi audit` (with clang), `haxeon dev`'s refusal, and a program under `run --watch` that it edits while it
runs, checking that the running program prints the new value and that the edit applied as a patch. Where the app template has a
runner for the platform it also creates the app, whose UI package comes from the release's registry, builds it through its runner
in development and release mode, running each for three frames with a capture (a C toolchain, and on Linux GTK's development
files, are needed), patches the app running under `run --watch` (headless under `xvfb-run` on Linux; not on Windows), and
builds and runs programs with `nativekit` and with `credentials` from the same registry, checking that NativeKit was built once. It
checks that no compiler was built from sources and, on Linux and macOS, that the resident compile server is the expected compiler.
With `--aot` it times the same cold build without `bin/haxeon-aot`, which also exercises the bytecode fallback.

### The release workflow

`.github/workflows/release.yml` runs on `v*` tags and by hand (workflow_dispatch). One job per platform (Linux x86-64 and arm64,
Windows x86-64, macOS arm64) builds the VM and the CLI in release mode and the compiler ahead of time, packages, smoke-tests
the archive and uploads it. It runs no test suites; the macOS job may fail without failing the run. A final job downloads the
archives and writes `SHA256SUMS`. For a tag it then checks that the tagged commit is on `main` and has a successful
`ci.yml` run, and creates the GitHub release with the archives and checksums, or uploads them to the release if it exists.
Run by hand, it stops before that: the archives are the run's artifacts. A tag's version must be the CLI's version,
optionally with a suffix (`v0.3.0`, `v0.3.0-rc.1`).

The Windows job builds with MSVC, as `ci.yml` does, and the compiler ahead of time with clang-cl; `haxeon dev package`
takes the executable and its `haxeon-aot.pdb`. That step runs in PowerShell, as Git Bash's `link.exe` would come before
MSVC's on `PATH`. `aot-msvc.yml`, run by hand, checks the stack traces of programs built with MSVC's toolchain.

### A checkout's stale compiler

In a checkout the executable is current only until the sources change. A build with a stale one prints one line,

```
note: haxeon-aot is older than the sources, so the CLI and the compiler run on the VM (a slower start); rebuild it with "haxeon dev aot"
```

unless it prints no progress (`--quiet`, `--verbosity quiet`, a script), and `haxeon doctor` reports it as stale with the
same remedy. Nothing rebuilds it automatically.

## API documentation

Haxeon recognizes Haxe documentation comments beginning with `/**`. Their
Markdown and `@param`, `@return`/`@returns`, `@deprecated`, `@see`, `@throws`,
`@exception`, and `@since` tags are shared by editor hover, completion, and
signature help.

The compiler can describe the public API as JSON ([API_MODEL.md](design/API_MODEL.md)).
Use `--api-json` with `--no-output`: this types the sources without building a module or requiring an entry.
From a checkout, for example:

```sh
scripts/haxeon dev run compiler.driver.HaxeonCompiler --no-output --api-json=out/api.json \
  --root=tests/fixtures/api-model tests/fixtures/api-model/sample/Main.hx \
  tests/fixtures/api-model/sample/internal/Detail.hx
```

`tests/integration/test-api-model.sh` checks this fixture against expected JSON.

## Performance rules for compiler code

- **Iterating a Map copies its keys out first.** On a hot path keep an array next to the map, filled where entries are added, and
  iterate that. To count or to ask whether it is empty, use `map.size()`.
- **Hash a name once.** A name used for several lookups in a pass (a callee, a local) is looked up once to get a dense number, and the
  per-name state after that is an array indexed by it (see `IrSsaVariables`, `IrInliner`).
- **Allocation sites come from the allocation census, not the profiler.** `HAXEON_COMPILER_ALLOC_CENSUS=<file>` on a build and
  `haxeon heap allocations <file>` rank where a build allocates (stacks sampled by bytes, exact counts by type). The profiler's alloc samples
  carry only the allocator's return address and cannot name a site.
- **Do not build a key or a list to look something up or to iterate once.** A prefix test with `a + "."` per element, a `[x, y]` literal returned
  from a helper that callers only loop over, and a `"len:owner:field"` map key each allocate per call; the census found them at 6.9%, 4.4% and 1.7% of a
  cold build's bytes. Group once and look up by the parts (`IrInlineEnumEligibility`, `IrOptionalFieldStorage`), or give the helper `count`/`at`
  (`IrBody.operandCount`/`operand`). A callback is no substitute: a closure that captures allocates at each call.
- **A new map keyed by a string that a pass fills and a hot loop reads is a candidate for the two rules above**; check a profile share before
  and after (`hlprof-live`, folded stacks), not the wall time of a loaded machine.
