# Delta emission (design note)

Status: accepted, option (a): plain builds keep writing whole files and the edit-to-run loop uses live patches. The
benchmark row (`haxeon-live` in `benchmarks/compile-speed`), which the numbers below come from, slice 2 (the inputs report
from memoized digests) and slice 3 (the live compile gap, "As built in slice 3") are implemented.

**Question.** Should a build after an edit emit a delta of its output instead of the whole output? Dart's frontend server
answers a body edit at 3,000 units in about 0.1 s with a kernel delta (`delta.dill`); `haxeon build` takes 1.2 to 1.6 s
and writes the whole HLB 9 file. The question is how much of that gap is the output, and what a delta would change.

**What there is today.**

- A plain build (`haxeon build`) encodes only the sections whose encoding changed (`HlSectionWriter.write` with the
  previous build's section cache), then assembles and writes the whole `build/host/main.hl` from the section bytes, then
  its sidecars: `.functions`, `.hli`, `.live.*`, `.build-id`, the inputs report (`.inputs.json`), `.descriptors`.
- A live build (`haxeon run --watch`) emits HLP 12: the sections whose digests differ from the build the running module
  acknowledged, with renames, guards and migrations by key ([MODULE_SECTIONS.md](MODULE_SECTIONS.md), section 4). It
  publishes the patch and its stamp first and writes the whole module and the sidecars afterwards (`deferFullModule`); the
  compile server answers the request before it writes the module, its build id and its `.live.full` marker, so the full
  file is off the edit's path. The fork's patch linker applies it without compiling unchanged functions again.
  So a delta format exists, one, and the edit→run loop already uses it.

## Measured

All on an Intel Core Ultra 9 285H laptop (16 cores) under a load average of 10 to 20 from other work: the compile server
built ahead of time (`haxeon-aot`), pinned to the performance cores, main-thread `instructions:u` counted as perf-guard
counts them (`ThreadCounter`). Walls vary with the load by ±10–20%; instructions vary by under 2% except a session's first
edit. The phase times are the server's `--verbosity=detailed` reports.

### 1. Where a plain build's time goes

The compile server sent `haxeon build`'s request directly (as the `haxeon-server` row), 4 body and 4 signature edits per
size, medians. **Output** is everything after lowering that produces bytes: the changed sections' encoding (with the
patch where there is one; the `patch=` phase), the whole file assembled and written (`encode=`), and the sidecars
(`write=`). Source snapshots for the debug sections (`snapshots=`) are listed apart: they are attached to the lowered
module, which a delta would need too. The instruction column splits the request's count by the phases' share of its time.

| units (main.hl) | edit | request | instructions | output | sections | whole file | sidecars | snapshots |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 300 (1.9 MB) | body | 90 ms | 0.32G | 14 ms (16%) | 1.8 ms | 1.2 ms | 11 ms | 1.9 ms |
| 1,200 (7.4 MB) | body | 409 ms | 1.13G | 49 ms (12%) | 5.3 ms | 5.5 ms | 38 ms | 8.7 ms |
| 3,000 (18.5 MB) | body | 1,281 ms | 2.71G | 137 ms (11%), ≈0.29G | 18 ms | 28 ms | 92 ms | 31 ms |
| 300 | signature | 983 ms | 3.84G | 82 ms (8%) | 69 ms | 1.9 ms | 11 ms | 2.9 ms |
| 1,200 | signature | 3,724 ms | 15.0G | 324 ms (9%) | 278 ms | 11 ms | 41 ms | 12 ms |
| 3,000 | signature | 9,720 ms | 37.3G | 800 ms (8%), ≈3.07G | 671 ms | 25 ms | 90 ms | 32 ms |

Ranges over the 4 edits: body request 1,174–1,332 ms at 3,000 units, output 135–165 ms; signature output 772–842 ms.
A no-op request (nothing changed, sent to the server) still writes everything: 138 ms of 501 ms at 3,000 units.

The sidecars, timed one by one in a local build (not committed), at 3,000 units: **the inputs report is 86 ms** of the 92
(it hashes every module's text with SHA-256 on every build, `CompilerDriver.inputsReport`), `.functions` 3.5 ms, the rest
under 1 ms together. At 300 units it is 10–12 ms of 11.

What scales with what:

- **Sections** scale with what changed: 2 of 3,085 sections on a body edit, 3,001 on a signature edit (every unit uses
  `Holder<T>`). A delta carries exactly these bytes, so it saves none of this.
- **The whole file** scales with the program: 1.2, 5.5 and 28 ms (about 1.5 ms per MB). A delta saves this: **2% of a body
  edit at 3,000 units**, 1% at 300 and 1,200, under 0.3% of a signature edit.
- **The inputs report** scales with the program and changes with one module. It is not output a delta replaces; it is a
  whole-program floor of its own, 7% of a body edit at 3,000 units.
- The rest of a body edit at 3,000 units is the compile: `ir-assembly` 579 ms, the front end 82 ms, typing and IR
  generation 144 ms, the backend 140 ms, `abi` 61 ms: the whole-program floors of [QUERY_ENGINE.md](QUERY_ENGINE.md).
  That is where Dart's 0.1 s is lost, not in the output.

### 2. The live loop beside the plain build and Dart

`benchmarks/compile-speed/run.py --edits --no-cold --sizes 1000,3000 --only haxeon,haxeon-server,haxeon-live,dart-kernel`,
medians of 3. `haxeon-live` runs `haxeon run --watch` on the program (given the live entry points) and times each save
to the running program's patch-applied event; after each edit the patched program prints the checksum from its new code,
which the benchmark checks.

| units | entry | stops at | body edit | signature edit | peak | resident |
|---|---|---|---:|---:|---:|---:|
| 1,000 | dart-kernel | kernel delta written | 29 ms | 2.48 s | 379 MiB | 338 MiB |
| 1,000 | haxeon-server | main.hl written | 327 ms | 3.08 s | 1,128 MiB | 1,102 MiB |
| 1,000 | haxeon-live | patch applied in the running program | 548 ms | 3.33 s | 1,930 MiB | 1,921 MiB |
| 1,000 | haxeon | main.hl written, through the CLI | 570 ms | 3.36 s | 1,175 MiB | 1,105 MiB |
| 3,000 | dart-kernel | kernel delta written | 112 ms | 7.70 s | 934 MiB | 893 MiB |
| 3,000 | haxeon-server | main.hl written | 1.22 s | 9.88 s | 3,243 MiB | 3,132 MiB |
| 3,000 | haxeon | main.hl written, through the CLI | 1.62 s | 10.28 s | 3,303 MiB | 3,131 MiB |
| 3,000 | haxeon-live | patch applied in the running program | 1.97 s | 10.17 s | 5,297 MiB | 5,264 MiB |

Spread: haxeon-live body edits 1.96–2.36 s at 3,000 units (the first of the session is the slowest), signature edits
9.90–10.32 s.

The live body edit at 3,000 units, by stage (perf-guard's live stages): watch 73 ms, client 25 ms, **compile up to the
published patch 1,868 ms**, pickup 1 ms, apply 9 ms (one function compiled). The full module and the sidecars follow in
113 ms after the patch is applied. On a signature edit, apply is 584 ms: the runtime compiles the 3,004 functions whose
linked code changed.

So the delta is already there and costs nothing on the path, yet the live loop is *slower* than the plain build, because
a live compile does more than a plain one. At 3,000 units, a body edit, live against plain: IR verification 140–150 ms
against none (`irVerified = !livePatching`), `abi` 197 against 61 ms, cache preparation 168 against 42 ms, backend
lowering 290 against 65 ms, sections and patch 80 against 18 ms; about 0.7 s in all. Memory too: the live session keeps
two servers (the live host's build has its own) and the running program, 5.3 GB against 3.1 GB.

## Options

**(a) Keep plain builds writing whole files; the edit→run loop uses live patches.** This is today's split. A plain build's
output is a file other tools read whole (the VM, the debugger, the AOT step, Android's HXR on a reload), and writing it is
2% of a body edit. The edit→run loop already has a delta that is applied without restarting.

**(b) Plain builds emit a patch (HLP 12) and write the whole file on demand.** One format, no second one: the patch of a
plain build would be the sections whose digests differ from the last written file's, with no renames, guards or
migrations (a plain build has no running module), and the base named by its build id. Applying it to its base must give
the whole build byte for byte, which the build can check as `--check-reuse` checks reuse: under that option it writes the
whole file too, applies the patch to the previous file and compares. A lost or mismatched base (another tool rewrote the
file, a fresh checkout, a `--build-mode` change) falls back to the whole file. Consumers:

- `haxeon run` and the VM: the loader reads one file; it would read base plus patch, or the CLI applies the patch first,
  which is the write a delta was meant to save.
- Hot reload: already HLP 12, from the live build's layout (identity relocations, reserved slots, a shared section that
  declares every native). A plain build's sections are laid out afresh, so its patch could not be applied to a running
  module: it would be a file delta in HLP 12's encoding, not a live patch.
- Debugger (`hld`, DAP): reads the `.hl` file and links it with `HlStaticLink`; it would need the whole file.
- AOT: builds from the compiler's own static link, not from the file; unaffected.
- Android HXR: sends the whole HLB and HLI on a reload and `.hlp` on a patch; unaffected.

Every consumer but the patch linker wants the whole file, so (b) moves the whole-file write to the first reader, and the
saving at best is the 28 ms at 3,000 units. Costs: base tracking in the CLI and server, a patch-application step in
`haxeon run` or the loader, the byte-for-byte check, and a second meaning for `.hlp`.

**(c) Leave the format alone and cut what is not output.** The whole-file write is the only part a delta removes, and it is
the smallest. The inputs report is three times as large and is a whole-program floor that a per-module digest memo
removes (a module whose text did not change keeps its SHA-256; the session already knows which changed). The live
loop's extra compile work is five times as large again.

## Recommendation

Option (a), with (c)'s cuts, and no delta emission for plain builds now:

1. **Benchmark row** (landed with this note): `haxeon-live` beside `haxeon`, `haxeon-server` and `dart-kernel`, so the
   comparison with Dart's delta is like for like (both stop at an incremental artifact; Haxeon's is also applied).
2. **Inputs report from memoized module digests** in plain and live builds: about −86 ms of a 1.28 s body edit at 3,000
   units (−7%), −10 ms of 90 ms at 300. Checked by the inputs report staying byte-identical. Landed: a module keeps the
   SHA-256 of the text it was given until it is given other text (`ModuleState.loadedDigest`). perf-guard's incremental
   session asks for no inputs report, so the measure is the `haxeon-server` request: main-thread instructions of a no-op
   1.41G → 0.66G and of a body edit 2.69G → 1.93G at 3,000 units, 0.594G → 0.280G and 1.13G → 0.81G at 1,200, 0.165G →
   0.073G and 0.319G → 0.228G at 300. What the report still costs per build is writing its rows as JSON, about 10 ms at
   3,000 units.
3. **Close the live compile gap**: IR verification, `abi`, cache preparation and lowering in live builds, against the plain
   path's numbers above; measured by the `haxeon-live` row and perf-guard's live part. Target: a live body edit no slower
   than `haxeon-server`. Landed ("As built in slice 3").
4. **Revisit (b) only when the whole-file write is a large share**: when a body edit at 3,000 units is under about 0.3 s
   (after the `ir-assembly` floor work), the 28 ms write would be about 10%. Then the cheaper step is likely writing only the
   changed byte ranges of the file in place, or answering the CLI before the write as live builds publish their patch
   first, rather than a second meaning for `.hlp`.

## As built in slice 3

Each part of the gap was whole-program work a live build did on every edit and a plain build does not, or does once per
change:

- **IR verification** (140–150 ms). A plain build verifies its final IR in the pipeline, with the memoized verifier stage
  (`IrVerifyStage`: a function is checked again when it was made again or read a fact whose answer changed). A live build
  skipped that stage and verified in the backend instead (`HlLower`): the program-level checks and the inline-enum check of
  every function, which decoded every body and left the blocks on it, then the regenerated functions. A live build now
  verifies in the pipeline as a plain one does, `--check-reuse`'s full check included, and the backend verifies only what the
  assembler makes after it, the adapters of retired slots. Live initializers say they are generated (`OtherFunction`), which
  that check asks of every function named like a helper. So per-edit verification is not needed beyond what a plain build
  does: it protects the lowering from IR a pass got wrong, and the memoized stage gives that for the functions an edit makes.
- **`abi`** (197 against 61 ms). Planning compared every table of the runtime ABI, aligned every lambda group and split every
  object description to find the functions prototypes dispatch to, twice. `RuntimeAbi.describe` keeps a table that reads the
  same, so the planner and the alignment skip a table that is the last one; the dispatched functions are worked out only
  when a signature changed.
- **Cache preparation** (168 against 42 ms). The assembler copied its function cache, the last program's names and the
  section digests for the candidate; made the signature text of every function to find moved ones; and built the program's
  names four times. The cache is copied on write, the maps a build replaces whole are shared, a function that is the object the
  cache holds keeps its signature, and the names are made once.
- **Lowering** (290 against 65 ms). Besides verification: every object was planned for patching (fields interned, prototype
  names compared) and every declaration lowered again. Objects that read the same as the last plan's (`IrDeclarationEquality`)
  are not planned again, and a live build keeps what lowering made of its declarations while they read the same and nothing
  was renamed or redefined (`HlPublishedFunctions.declarations`), as a plain build does (`HlLoweredDeclarations`).
- **Sections and patch** (80 against 18 ms). A live build's sections were checked one by one against what each reads; a plain
  build's continue the last layout, holding every section its changed functions do not touch. Live tables only grow within a
  layout, so a live build's relocations are numbered (`HlRelocations.identity` with a serial) and say which functions were
  lowered again, and its sections continue the published ones unless a rename or a filled reserved slot changed what they
  name (`HlPublishedFunctions.serial` is then 0). A live section keeps its owned definitions, which a later build that does
  not continue compares.
- **Frontend** (not in the first count). Lambda places (`PositionalName.placeOf`) were read from the decoded blocks of every
  positionally named function and the parameter defaults made for every function. Places are read from body rows and kept
  while the files of their anchors read the same (`PositionalPlace`); defaults are asked of the moved functions only.

**Measured** (`run.py --edits --no-cold --only haxeon-live,haxeon-server --sizes 1000,3000`, paired runs of the parent
and this change, load 12–25, medians of 3):

| units | entry | body edit before | body edit after | signature edit before | signature edit after | peak before | peak after |
|---|---|---:|---:|---:|---:|---:|---:|
| 1,000 | haxeon-server | 0.301 s | 0.309 s | 2.74 s | 2.83 s | 1,134 MiB | 1,133 MiB |
| 1,000 | haxeon-live | 0.562 s | 0.400 s | 3.01 s | 2.90 s | 1,801 MiB | 1,729 MiB |
| 3,000 | haxeon-server | 1.191 s | 1.140 s | 9.30 s | 9.18 s | 3,274 MiB | 3,273 MiB |
| 3,000 | haxeon-live | 1.982 s | 1.292 s | 9.81 s | 9.06 s | 5,019 MiB | 4,863 MiB |

The live row stops at the patch applied in the running program, from the save: at 3,000 units its body edit is the watch
(68 ms), the client (17 ms), the compile up to the published patch (1,192 ms, was 1,878 ms) and the apply (16 ms): the
compile is within 5% of the plain request's 1,140 ms, inside the run-to-run spread of ±10% under this load, and at 1,000 units
330 ms against 309 ms. The server's work of an edit at 3,000 units, `instructions:u` of its threads but the collector's
(`perf stat --per-thread`, three edits each): a body edit 9.8G → 3.6G, a signature edit 70.3G → 53.6G. perf-guard's live part,
the parent and this change one after the other: the UI app's median body edit 1,009 → 431 ms, save to applied (baseline 848
ms), its signature edit 1,839 → 830 ms; the small program's are within its noise. Its server's live data after the growth
session is 301.9 → 301.3 MB on the UI app and 7.55 → 7.65 MB on the small program, one step of the census: what a live build now
keeps for the next (its lowered declarations, its last object plan, the layout its sections continue) outweighs the bodies it no
longer decodes only on the larger program.

**Memory.** After body edits the live server holds what the plain one does: 1,263 MB of live data against 1,241 MB at 3,000
units (heap census at the end of each request). The rest of the live session's resident set is the running program (about 0.2
GB, 0.47 GB after signature edits), the CLI (0.1 GB), the live host's build worker (0.16 GB), and what the live server keeps to
take back acknowledged publications: up to three (`CompilerPublication.RETRACTABLE`), each with a snapshot of the session, which
after a signature edit shares little with the current state (+340 MB of live data per signature edit at 3,000 units). The host's
build worker is no longer kept resident by the watch's pings (`LiveHostBuild.program` builds with a session of its own).

## Decisions for the user

1. Approve (a) with slices 2 and 3, and no delta emission for plain builds now.
2. Whether `haxeon-live` goes on the website's table (it is in the label map; the next published run would show it).
