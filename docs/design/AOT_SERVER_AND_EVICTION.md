# The compile server ahead of time, and what it keeps

Status: measured 2026-12-28 on `1f0a611fd8` plus the fixes described here. The idle-pause fix is built; the levers at the end are
not. [SERVER_MEMORY.md](SERVER_MEMORY.md) has the retention design this builds on.

In short:

- The compile server already runs ahead of time whenever `haxeon-aot` is current. It starts 7 times faster than on the VM, idles
  at 47 MB instead of 118, and holds 53 to 62 MB less with a session loaded. Edits are as fast or faster.
- An idle server grew by what its own pause left behind. It no longer does: 632 → 473 MB on the 1000-unit program,
  2177 → 1351 MB on the compiler's own sources.
- Neither gets a server under 150 MB. Live data alone is 295 MB for 1000 units, spread over the forms a warm edit reads.

## How it was measured

Two programs: the 1000 generated units of `benchmarks/compile-speed` in development mode, and the compiler compiling its own
sources (`compiler.driver.CompilerMain`) in release mode. One session per run, driven over the server's protocol: a cold build, no-op
rebuilds, body edits, three signature edits, then an idle pause. Servers alternated, VM then AOT, as the machine (20 cores) was
shared with other builds at a load of 14 to 20. Wall times are therefore medians with the minimum beside them, and differences under
about 20% mean nothing. Memory does not depend on the load and repeats to within 1%. MB are 2^20 bytes throughout.

## Where the live data is

`HAXEON_COMPILER_CENSUS=1` makes the server release a session's owners one at a time after its first build and print the live heap
after each. A row is what only that owner kept, given those above it. A census by path (`HAXEON_PEAK_CENSUS`) charges
shared data to the owner nearest the roots instead, and misleads: it gives the cached compile result 65 MB of the self-compile
session, which frees nothing when it goes.

| released, in order | 1000 units, MB | self-compile, MB |
|---|---|---|
| **live after the cold build** | **295.3** | **1065.0** |
| compile result, pipeline snapshots | 0.3 | 1.5 |
| typed program and typed functions (bodies are gone since the build) | 0.2 | 0.3 |
| syntax trees, tokens, canonical declarations | 21.1 | 40.7 |
| source texts | 0.9 | 5.0 |
| modules' session records | 2.1 | 6.2 |
| `DemandIrSnapshot` | 0.0 | 0.0 |
| generated IR and objects | 4.8 | 12.1 |
| IR stage memos | 71.0 | 297.2 |
| HashLink functions and assembler | 6.9 | 53.6 |
| HashLink sections | 0.8 | 1.8 |
| function map and descriptors | 0.3 | 4.0 |
| declaration facts | 18.5 | 52.6 |
| declaration owners | 0.6 | 0.4 |
| other query kinds | 37.7 | 131.6 |
| session scope | 3.0 | 8.9 |
| the rest of the session | 103.4 | 360.1 |
| the process without a session | 23.7 | 89.0 |

"The rest of the session" is mostly IR again: final functions that the stages' shared function column and the HashLink backend's memos
hold too, the stage facts, and the stored manifests. It goes only with the compiler. By owner, packed IR bodies (`IrPackedBody`) are the
largest single form at 22.6 and 196.4 MB.

So syntax is 4 to 7% of a session, typed bodies are already gone, and most of the rest is IR and what decides its reuse.

The live UI session on the AOT server, which this census was not run on, keeps 259.4 MB in all (perf-guard's
`aot_ui_server_live_bytes`).

Resident memory is more than live data. For the 1000 units at `request-done`:

| MB | VM | AOT |
|---|---|---|
| live blocks | 295 | 295 |
| outside the collector's pages (code, C heap, mark data) | 145 | 84 |
| resident | 456 | 393 |

## The VM against AOT

`CompilerClient` starts `haxeon-aot serve` whenever the executable beside the VM matches the compiler's sources
(`AotCompiler.programOf`), and the VM otherwise. `scripts/haxeon dev aot` builds and publishes it, a release ships it, and
`tests/aot/test-aot-compiler.sh` covers the server role. Nothing needed wiring, and no flag was added. CI's suites keep running on
the VM, as that suite removes the executable again.

| 1000 units (5 runs each) | VM median (min) | AOT median (min) |
|---|---|---|
| startup to accepting requests, ms | 355 (351) | 51 (50) |
| idle RSS before any build, MB | 118 | 47 |
| cold build, s | 2.89 (2.45) | 2.35 (2.27) |
| cold peak, MB | 637 | 568 |
| no-op, ms (15 in a row, one run) | 5.8 | 6.1 |
| body edit, ms | 35.7 (32.2) | 31.9 (26.9) |
| signature edit, ms | 652 (549) | 449 (411) |
| RSS after body edits, MB | 476 | 414 |
| RSS after signature edits, MB | 458 | 396 |
| peak RSS during a signature edit, MB | 607 | 548 |

| self-compile (2 runs each) | VM median (min) | AOT median (min) |
|---|---|---|
| cold build, s | 20.9 (17.6) | 16.6 (14.0) |
| cold peak, MB | 2207 | 2158 |
| body edit, ms | 184 (133) | 185 (139) |
| signature edit, s | 5.78 (5.37) | 5.67 (5.46) |
| RSS after body edits, MB | 1368 | 1315 |
| RSS after signature edits, MB | 1369 | 1314 |

AOT saves 53 to 62 MB whatever the program's size, about what the VM needs to load and compile the server's bytecode, so it matters
most to a small project. On the self-compile session its edit times are the VM's, within the noise.

## What an idle server kept

After ten idle seconds (`PAUSE_SECONDS`) the server writes its query store and compacts. Two things went wrong there:

- **The collection was skipped.** The pause compacted only if the collection after the last build had not. A large build's had,
  so after a signature edit the store's garbage stayed. Now writing the store always leads to the collection.
- **The parked workers held the job.** The store encodes bodies on the worker pool, which decodes every packed body. The parked threads'
  stack frames still pointed at that array, and a collection scans stacks conservatively: 57 MB of decoded bodies on the 1000
  units. `ProcessMemory.whileIdle` now stops the pool first, as `betweenRequests` did already.

| RSS, MB (VM) | after signature edits | after the pause, before | after the pause, now |
|---|---|---|---|
| 1000 units | 458 | 632 | 473 |
| self-compile | 1357 | 2177 | 1351 |

The AOT server ends the pause at 414 and 1303 MB. Live data after the pause is 297.0 MB on the 1000 units, against 295.3 before it.
All of this work happens in the pause: nothing on a request's path changed. perf-guard's incremental and live parts pass, with no
allocation or live-data metric more than 0.6% above its baseline; its instruction counts were skipped, as this machine does not
allow `perf`. `IdleServerMemoryMain` covers the workers: without the fix, all 128 MB of its finished job stay. The skipped
collection has no test of its own, as only a large program shows it.

## Evicting cold modules: not built

- **Restoring from the query store.** The furthest eviction can go is what a fresh server restored from its store holds. On the 1000
  units that is 408 MB of RSS against 455 for the server that built it, 81 MB of it the mapped store. Its first two body
  edits took 510 and 318 ms, not about 40, and it then held more (538 MB) than the server that built it (478).
- **Syntax trees.** Dropping every one frees at most 21 of 295 MB. A type added anywhere canonicalizes every module again, which
  would then parse every file again.
- **Typed bodies and the demand snapshot.** Nothing is left to evict.

The IR bodies are evicted since, at a pause and from the query store: [SERVER_MEMORY.md](SERVER_MEMORY.md), step 6.

## What is left

Under 150 MB for 1000 units means live data near 65 MB: AOT holds 84 MB outside the collector's pages. That is under a quarter of
today's, so no single cut gets there. By what each could give:

1. **IR per function** (71 MB of stage memos, and most of the 103 MB rest). A function is held in one form per stage that
   changed it. Keeping the first and last forms and making the others again needs a stage that can recompute an input on demand,
   which the stage driver cannot do yet (SERVER_MEMORY.md, step 4).
2. **Reuse records** (18.5 MB of facts, 37.7 of other kinds). One record per function per stage, about 200 kinds. Grouping them
   by module, for modules no recent build touched, could replace many with one; not prototyped.
3. **Memory outside the pages** (84 MB on AOT, whose whole process idles at 47). Not broken down here.
4. **Slack**: resident pages hold 60 to 100 MB more than live data right after a cold build, and 32 after a pause.

A body edit under 10 ms starts from a no-op of about 6 and an edit of 27 at best. The edit allocates 21 MB for one changed function, so
the way there is less work over the whole program per build, which perf-guard's edit-scaling slope measures.

## Wave 80 results: compact IR and reuse records

Measured 2026-12-28 against `7b038428e1`, with the programs above. No persisted format changed.

- **Live data after a cold build is 13% lower**: 295.2 → 258.3 MB on the 1000 units, 1065.4 → 927.7 on the self-compile. The 30%
  aimed at was not reached, nor for the largest row, the IR stage memos (25 and 28%).
- **Resident memory fell with it**, by 34 to 43 MB on the 1000 units and 131 to 159 on the self-compile.
- **Edit latency did not change** beyond the noise.

| released, in order | 1000 units, MB | self-compile, MB |
|---|---|---|
| **live after the cold build** | **295.2 → 258.3** | **1065.4 → 927.7** |
| compile result, typed program, source texts, session records | 3.5 → 3.5 | 13.0 → 12.9 |
| syntax trees, tokens, canonical declarations | 21.1 → 21.0 | 40.7 → 40.7 |
| generated IR and objects | 4.8 → 3.9 | 12.1 → 10.1 |
| **IR stage memos** | **71.0 → 53.6** | **297.2 → 214.3** |
| HashLink functions, assembler and sections | 7.7 → 7.7 | 55.4 → 52.4 |
| function map, declaration facts and owners | 19.4 → 18.9 | 57.0 → 56.0 |
| other query kinds | 37.7 → 36.3 | 131.6 → 128.2 |
| session scope | 3.0 → 2.3 | 8.9 → 7.4 |
| the rest of the session | 103.4 → 87.4 | 360.1 → 316.7 |
| the process without a session | 23.7 → 23.7 | 89.0 → 89.0 |

| MB | 1000 units, AOT | 1000 units, VM | self-compile, AOT | self-compile, VM |
|---|---|---|---|---|
| RSS after the cold build | 394 → 353 | 456 → 422 | 1254 → 1124 | 1300 → 1166 |
| RSS after body edits | 416 → 374 | 479 → 442 | 1317 → 1181 | 1368 → 1215 |
| RSS after signature edits | 400 → 358 | 462 → 427 | 1307 → 1164 | 1366 → 1207 |
| RSS after the idle pause | 418 → 379 | | | |
| cold peak | 574 → 553 | 632 → 626 | 2173 → 2134 | 2241 → 2186 |
| allocated by a cold build | 1200 → 1196 | 1198 → 1193 | 5786 → 5766 | 5779 → 5756 |

| median, ms | 1000 units, AOT | 1000 units, VM | self-compile, AOT | self-compile, VM |
|---|---|---|---|---|
| body edit | 25.1 → 24.9 | 27.1 → 28.4 | 98 → 97 | 107 → 104 |
| signature edit | 328 → 325 | 412 → 411 | 3424 → 3399 | 4058 → 4020 |

Latencies come from the two servers side by side with their edits alternating, on a quiet machine; the server against itself varies by
as much. Separate runs under load had hidden an 18% slower signature edit in an earlier version of this work.

What changed:

- **The forms of a function are packed together** (`IrPackedBody.packAll`): one stage's is mostly the one before, so they share an LZ4
  block and one text of names.
- **Query columns take the bytes their values need** (`NarrowColumn`), 1 to 3 per entry between builds, read in place by one masked load.
- **Facts are found through one flat index of ids** (`IrStageFacts`), and summaries keep their contributions in one pool
  (`QuerySummary`).
- **Lowered functions are packed between builds** (`HashLinkBackendSession.packLowered`), not while an edit waits: 4 to 5% of a signature
  edit, which pays for reading the packed forms. A build that follows at once waits for it.

A group holds at most 4096 words. At 32768, with small functions sharing groups, live data was 249.4 and 867.3 MB, but a signature edit
reads most forms of the large functions once each, and every read expanded the whole group: that was the 18%.

perf-guard: server live data is 13% below its baseline, and every allocation metric is within tolerance. Two language-server metrics fail.
`lsp_ui_warm_check_ms` fails alike on `7b038428e1` (275 ms against 120). `lsp_ui_lsp_steady_rss_bytes` is at its limit (222.3 MB against
222.2; 213 to 221 before): with one JIT thread the process starts 0.4 MB larger, and the rest is what the threads' heaps leave behind.

What is left is mostly outside the stage memos: HashLink's linked section index (11.5 and 57.5 MB), object inputs (9.3 and 15.9), the
parallel-safety closures (20.6 on the self-compile), syntax and declaration facts.

## Wave 82 results: lists, syntax and facts in columns

Measured 2026-12-28 against `cbb369452f`, with the programs above. No persisted format changed.

- **Live data after a cold build is 13 to 14% lower**: 259.2 → 226.3 MB on the 1000 units, 937.9 → 802.8 on the self-compile. The 20%
  aimed at was not reached.
- **Resident memory fell with it**, by 26 to 33 MB on the 1000 units and 132 to 138 on the self-compile. The cold peak did not move.
- **Edit latency on the 1000 units did not change** beyond the noise. **A signature edit of the self-compile is 2 to 5% slower** (2 to 3%
  more processor time), which reading the packed forms costs.

| released, in order | 1000 units, MB | self-compile, MB |
|---|---|---|
| **live after the cold build** | **259.2 → 226.3** | **937.9 → 802.8** |
| compile result, typed program, source texts, session records | 3.6 → 8.1 | 13.0 → 16.1 |
| **syntax trees, tokens, canonical declarations** | **21.0 → 10.6** | **40.8 → 23.0** |
| generated IR and objects | 3.9 → 2.8 | 10.4 → 8.6 |
| IR stage memos | 53.7 → 44.9 | 215.9 → 176.3 |
| HashLink functions, assembler and sections | 7.6 → 6.9 | 52.9 → 42.2 |
| function map, declaration facts and owners | 19.1 → 14.6 | 56.4 → 45.5 |
| other query kinds | 36.3 → 33.8 | 130.4 → 121.4 |
| session scope | 2.4 → 1.7 | 7.6 → 7.1 |
| the rest of the session | 87.6 → 79.1 | 320.7 → 272.8 |
| the process without a session | 24.0 → 23.8 | 89.8 → 89.8 |

Each row is what its release freed, so data that several rows hold counts in the last of them to go. That is the likely reason the first
row grew, where nothing was added; it was not traced.

| MB | 1000 units, AOT | 1000 units, VM | self-compile, AOT | self-compile, VM |
|---|---|---|---|---|
| RSS after the cold build | 353 → 322 | 420 → 387 | 1131 → 996 | 1182 → 1046 |
| RSS after body edits | 378 → 347 | 444 → 412 | 1193 → 1061 | 1242 → 1105 |
| RSS after signature edits | 358 → 331 | 424 → 397 | 1166 → 1028 | 1220 → 1082 |
| RSS after the idle pause | 377 → 349 | 442 → 416 | | |
| cold peak | 550 → 552 | 626 → 607 | 2131 → 2129 | 2186 → 2170 |
| allocated by a cold build | 1188 → 1185 | 1187 → 1184 | 5793 → 5822 | 5793 → 5801 |

| median, ms (the baseline against itself) | 1000 units, AOT | 1000 units, VM | self-compile, AOT | self-compile, VM |
|---|---|---|---|---|
| body edit | 24.1 (25.4) → 26.4 | 29.8 (28.7) → 28.5 | 102 (110) → 108 | 142 (143) → 139 |
| signature edit | 323 (330) → 321 | 387 (390) → 394 | 1681 (1665) → 1771 | 1842 (1817) → 1877 |

Three servers side by side with their edits alternating, on a quiet machine: 40 body and 30 signature edits of the 1000 units, 12 and 8
of the self-compile. Another pair of runs gave 25.4 → 24.9 and 296 → 305 (AOT), 26.6 → 28.1 and 385 → 384 (VM) on the 1000 units, and
signature edits of 1593 → 1623 and 1845 → 1909 on the self-compile.

What changed:

- **The frontend build is let go after a build** (`CompilerSession.betweenBuilds`): a provider's closure kept it, 5.2 and 11.9 MB.
- **Declaration facts are columns**, with names shared through one table (`DeclarationFacts`, `SharedNames`), and lists that hold nothing
  are one shared empty list.
- **Function lists share pages** (`IrFunctionList`): the stages' and walks' lists of the same functions differ in a few of them.
- **Query columns choose a base and a width for each 32 entries** (`NarrowColumn`) where that takes under half of one width for all.
- **A lowered function is one block of code and one of tables** (`HlFunction.packTables`): registers, debug assignments and locations.
  What it asked of the symbol tables is one `Bytes` (`HlRequestList`).

What each cost, and what paid for it: packed tables first made a VM signature edit 6% slower, until a build took columns and tables back
at once and expanded a function's forms in one native call. Runs of 64 entries allocated more in an edit than the guard allows; runs of
32 do not, for 2 MB more live data on the self-compile.

perf-guard passes: server live data is 13% below its baseline, the ahead-of-time UI server's 10%, the language server's 7%. A signature edit
allocates 2.9% more than its baseline, against 3% allowed, so the next change there has little room.

What is left is a long tail, about 1% each. Tried and dropped: packing source texts (each edit compares every module's), an LZ4 dictionary
across functions (needs a new native), and the use lists of the trimmed tables (their strings are held elsewhere too).
