# Compiling functions on first call

Status: proposed, nothing is built. The first step needs no VM work: ship and run desktop apps from release builds.

## Problem

`hl_module_init` compiles every function of a program before its first line runs. For a large app that is most of its
start. Measured on 2026-12-23 with Materia's desktop editor (Haxeon df4ceab38, Linux x86-64, on the performance cores),
from launch until one frame is captured and the app exits:

| | Development build (JIT) | Release build (`hlc`) |
|---|---|---|
| Start page | 6.1 to 6.3 s | 0.82 to 0.85 s |
| A house project | 7.8 to 8.5 s | 2.6 to 3.0 s |
| Peak memory (start page) | 619 MB | 342 MB |

Both draw the same picture of the house, pixel for pixel. In the development build:

- 56,157 functions are compiled, in 4.2 s: 2.4 s building SSA, 1.3 s allocating registers, 0.4 s writing code. They make
  74 MB of code.
- The start page calls 3,472 of them (6%), which take 0.30 s to compile and are 7 MB. The house calls 4,955 (9%): 0.80 s,
  13 MB.
- Cost is uneven. The 50 costliest functions take 1.2 s, and are mostly panels' `build` functions and generated document
  readers. Functions above 6,400 operations cost over twice as much per operation as small ones.

The counts come from a VM with a one-time trap on every function's entry; the times from a clock around each function.

## Release builds already solve this for users

`haxeon build --build-mode release` compiles Materia ahead of time today and needs no change. Its price is the build: the
generated C is 140 files, 902 s of processor time, 55 s on 16 cores. That suits an installed app, not an edit and
relaunch loop. Materia's README describes only the development build.

So what is left for the VM is the development loop: `haxeon run`, `run --watch`, tests, and tools without an AOT build.
Live reload already avoids a relaunch for the edits it can patch.

## Options for the development loop

| | Start page saved (estimate) | Risk |
|---|---|---|
| A. Make large functions cheaper to compile (done: compiling takes 1.3 s less) | up to about 1 s | Low: the code produced is the same |
| B. Compile on several threads | about 3.5 s | Medium: the JIT has shared state |
| C. Compile on first call | about 3.8 s | Higher: touches every place that holds a function's address |
| D. Keep compiled code on disk | up to about 4 s, after the first run | High: relocation and invalidation |

These are estimates from the figures above, not measurements of an implementation. The rest of the start page's time, about
2 s, is reading the bytecode, the app's own start and drawing; none of these options changes it.

**A.** `emit_load_reg_block` and `store_block_var`, which look up a variable's value through the blocks before it, are 17%
of the house launch's processor time. A register read far from its write walks and fills every block between. Every option
but D gains from this, and it also shortens the pauses C would introduce.

**B.** Functions are compiled one at a time into one buffer, and calls between them are resolved at the end from
offsets, so each could be compiled into a buffer of its own and joined in order. What has to be made safe first: the JIT's
static state (`current_ctx`, `callback_natives`, `jit_static_ints`), type layouts created on demand, and the constant table.
The whole program is still compiled, so the memory stays.

**C.** The VM has most of the mechanism. A patchable module gives each function a fixed entry, reached through
`functions_ptrs`, that can be redirected while threads run (`module_init_patch_entries`, `hl_module_redirect_slot`,
`hl_jit_patch_entry_jump`), and live patches compile functions into code of their own (`hl_jit_patch_code`).

## Compile on first call: sketch

1. **Entries.** Reserve one address range for the module: a table of entries, then room for code. Every address the
   program can hold (`functions_ptrs`, prototypes, static closures, direct calls) is an entry. An entry first calls a
   common stub with its slot.
2. **First call.** The stub saves the argument registers, takes the module's compile lock, and compiles the function
   unless another thread already has. It then rewrites the entry as a direct jump with one aligned store, restores the
   registers and jumps to the code.
3. **Identity.** An address is always the entry, never the body, so comparing closures and patching keep working. A later
   direct call may go straight to a body only in modules that are not patchable.
4. **Lookups.** Stack traces, the profiler, the debugger and the unwind data assume one block of code, with every
   function's position known when the module starts. They need the filled part of the range, sorted by address, published so
   a sampling signal can read it without a lock.
5. **Collector.** Compiling allocates and can create type layouts. The thread doing it is inside a call whose arguments are
   only in registers, so the stub's saved registers must be scanned as roots.

What it costs:

- **Pauses.** The first call of a large function happens during use. The worst seen is 161 ms (`ArchKitPanel.plan`), then
  82 ms; 74 of the house's 4,955 functions take over 1 ms. A background thread can compile the rest once the app is idle, but
  that gives back the memory saved. Option A should come first.
- **Late errors.** A function the JIT cannot compile fails at its first call, not at start. Tests should keep compiling
  everything up front.
- **A jump** on each call that goes through an entry.
- **Two modes to test**, on x86-64 and ARM64, with live reload, the debugger and the profiler.

It must stay off for a debugger session and for `hl_code` dumps at first, and be a typed option rather than a define.

## Recommendation

1. Now: use release builds for installed and demonstrated copies of Materia, and say so in its README.
2. Then A, with a byte-identical code check: the smallest risk, and useful whichever option follows.
3. Measure again, then choose between B and C. Prefer B if a trial on Materia gets near its estimate: programs behave
   exactly as now after they start, with no pauses and no new states for the debugger, profiler or live reload. Choose C if
   the 74 MB of code matters, or if smaller machines without spare cores are a target.
4. Not D: ahead-of-time code already covers the runs that would profit.
