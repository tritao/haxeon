# Bundled C/C++ Toolchain Spike (`zig cc`)

Status: empirical spike completed (2026-12-27) on `x86_64-linux` (Ubuntu 24.04, GCC 13.3.0, Clang 18.1.3, CMake 3.30.5, Ninja 1.11.1) with pinned official Zig `0.14.1` (Clang 19.1.7 / LLVM 19 / LLD).

## Executive Summary & Go / No-Go Verdict

| Scope | Recommendation | Summary |
| --- | --- | --- |
| **Linux (`x86_64-linux-gnu`)** | **GO** (lazy-downloaded `ToolchainProvider`, default fallback when no system compiler is present, opt-in via `HAXEON_TOOLCHAIN=zig` or `haxeon setup zig`) | Full stack builds and passes tests: pinned `libffi`, `vendor/hashlink` + Haxeon runtime + BLAKE3 SIMD ASM (**202/202 targets**, **14.33 s** cold vs GCC **15.00 s**, **17/17** native tests pass), NativeKit Core+GPU+Canvas+HarfBuzz+Skribidi (**311/311 targets**, **66.75 s** cold, **71/71** runnable tests pass), console AOT (`tests/perf/small-project`, **1.60 s** cold), and full desktop GUI AOT (`packages/ui/examples/ui_showcase`, **602/602 targets**, both `--ui-smoke-test` and `--smoke-test` pass). Drops GLIBC floor from `GLIBC_2.38` + `GLIBCXX_3.4.32` down to **`GLIBC_2.29`** (or `2.28` with one 3-line `dlsym` guard) and **zero `libstdc++.so.6` dependency**. |
| **Windows — Full-Stack `x86_64-windows-gnu`** | **GO (staged)** | Zero Visual Studio Build Tools and zero VC++ Redistributable required. Cross-compiled from Linux: **35/35** Haxeon runtime + AOT + app + BLAKE3, **43/43** HashLink core+std, **10/10** NativeKit core, **4/4** NativeKit GPU/Sokol D3D11, and **4/6** NativeKit Win32 (2 trivial portability fixes), plus linked a complete **1.71 MiB** stripped `perf-small-project.exe` importing only inbox Windows 10/11 system DLLs + UCRT (`api-ms-win-crt-*`). Requires shipping `lib/windows-x86_64-gnu/` in the Windows SDK, a GNU Windows `libffi` build (or ADR 0017 removing `libffi`), and 2 small NativeKit Win32 fixes + `-gdwarf` for AOT stack traces. |
| **Windows — Mixed GNU Packages + MSVC VM/SDK** | **NO-GO** | Do not mix `zig cc` (`windows-x86_64-gnu`) with an MSVC-built VM/SDK (`windows-x86_64-msvc`). Static archives (`libhl-aot.lib`, `libhaxeon-app.lib`) cannot link across the MSVC/MinGW seam, `HaxeonConfig.cmake` explicitly partitions ABIs by `lib/<target>`, C++ ABIs (`libc++` Itanium vs `MSVCP140` MSVC) are incompatible, and debug info formats diverge (DWARF vs PDB). |
| **Windows — `clang-cl` (`x86_64-windows-msvc`)** | **NO-GO for bundling** | Zig does not (and legally cannot) bundle Microsoft's Windows SDK / MSVC UCRT headers (`zig cc -target x86_64-windows-msvc` fails immediately with `fatal error: 'stdio.h' file not found`). Eliminates none of the Windows SDK installation friction unless users accept Microsoft's EULA via external tools (`xwin`), which Haxeon cannot redistribute. |
| **macOS & Android** | **Keep native toolchains** | macOS keeps Xcode Command Line Tools (Apple SDK is non-redistributable); Android keeps the NDK (`haxeon setup android`). |

---

## 1. Pinned Zig Release & Footprint Analysis

Haxeon already contains an initial opt-in installer (`cmake/haxeon-zig-toolchain.cmake`) and wrapper helper (`src/build/native/ZigToolchain.hx`) pinned to **Zig `0.14.1`** (bundling Clang `19.1.7`, LLVM 19, LLD, `compiler_rt`, LLVM `libc++`/`libc++abi`/`libunwind`, glibc/musl/mingw-w64/Darwin headers).

### 1.1 Official Release Sizes & Checksums (`ziglang.org/download/index.json`)

| Version (Date) | Target | Compressed Archive | Size | SHA-256 |
| --- | --- | --- | --- | --- |
| **0.14.1** (2025-05-21, tested) | `x86_64-linux` | `zig-x86_64-linux-0.14.1.tar.xz` | **46.81 MiB** (`49,086,504 B`) | `24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c` |
| **0.14.1** | `aarch64-linux` | `zig-aarch64-linux-0.14.1.tar.xz` | **42.87 MiB** (`44,954,692 B`) | `f7a654acc967864f7a050ddacfaa778c7504a0eca8d2b678839c21eea47c992b` |
| **0.14.1** | `x86_64-windows` | `zig-x86_64-windows-0.14.1.zip` | **78.42 MiB** (`82,229,343 B`) | `554f5378228923ffd558eac35e21af020c73789d87afeabf4bfd16f2e6feed2c` |
| **0.14.1** | `aarch64-windows` | `zig-aarch64-windows-0.14.1.zip` | **74.51 MiB** (`78,125,379 B`) | `b5aac0ccc40dd91e8311b1f257717d8e3903b5fefb8f659de6d65a840ad1d0e7` |
| **0.14.1** | `x86_64-macos` | `zig-x86_64-macos-0.14.1.tar.xz` | **48.68 MiB** (`51,044,512 B`) | `b0f8bdfb9035783db58dd6c19d7dea89892acc3814421853e5752fe4573e5f43` |
| **0.14.1** | `aarch64-macos` | `zig-aarch64-macos-0.14.1.tar.xz` | **43.78 MiB** (`45,903,552 B`) | `39f3dc5e79c22088ce878edc821dedb4ca5a1cd9f5ef915e9b3cc3053e8faefa` |
| 0.17.1 (2026-11-02, latest stable) | `x86_64-linux` | `zig-x86_64-linux-0.17.1.tar.xz` | **54.75 MiB** (`57,411,036 B`) | `3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a` |
| 0.17.1 | `x86_64-windows` | `zig-x86_64-windows-0.17.1.zip` | **95.70 MiB** (`100,343,666 B`) | `b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e` |

URL pattern: `https://ziglang.org/download/<VERSION>/zig-<ARCH>-<OS>-<VERSION>.<tar.xz|zip>`.
Note: Windows archives are `.zip` (deflate), explaining why `x86_64-windows` is 78.42 MiB vs `46.81 MiB` for `.tar.xz` on Linux.

### 1.2 Extracted Breakdown & Stripped C/C++-Only Subset (`zig-x86_64-linux-0.14.1`)

The `zig` executable is a single statically linked, stripped ELF binary (`file`: `ELF 64-bit LSB executable, x86-64, statically linked, stripped`; zero dynamic library dependencies).

| Component | Apparent Bytes | Size (MiB) | Share | Required for Linux `zig cc`/`c++`? |
| --- | ---: | ---: | ---: | --- |
| `zig` binary (Clang 19 + LLVM 19 + LLD + Zig) | `164,675,136` | `157.05` | 52.9% | Yes |
| `lib/libc` (all targets combined) | `101,262,232` | `96.57` | 32.5% | Partial |
| &nbsp;&nbsp;↳ Windows (`mingw` + `any-windows-any`) | `75,426,200` | `71.93` | 24.2% | Only for Windows targets |
| &nbsp;&nbsp;↳ Linux/glibc (`glibc` + `any-linux-any`) | `10,455,228` | `9.97` | 3.4% | Yes |
| &nbsp;&nbsp;↳ macOS (`darwin` + `any-macos-any`) | `6,680,874` | `6.37` | 2.1% | No |
| &nbsp;&nbsp;↳ musl (`musl` + `generic-musl`) | `3,486,241` | `3.32` | 1.1% | No |
| &nbsp;&nbsp;↳ WASI (`wasi` + `wasm-wasi-musl`) | `1,079,600` | `1.03` | 0.3% | No |
| `lib/std` | `13,799,232` | `13.16` | 4.4% | **Yes** (see below) |
| `lib/include` (Clang resource headers) | `12,251,533` | `11.68` | 3.9% | Yes |
| `lib/libcxx` + `libcxxabi` + `libunwind` | `9,854,577` | `9.40` | 3.2% | Yes (C++) |
| `lib/compiler` | `4,095,240` | `3.91` | 1.3% | No |
| `lib/tsan` | `3,050,875` | `2.91` | 1.0% | Only for `-fsanitize=thread` |
| `doc/` + `lib/docs/` | `1,215,324` | `1.16` | 0.4% | No |
| `lib/compiler_rt` + `compiler_rt.zig` | `674,161` | `0.64` | 0.2% | Yes |
| `lib/fuzzer` + `fuzzer.zig` | `55,721` | `0.05` | <0.1% | No |
| **Total official extracted** | **`311,139,318`** | **`296.73`** (`340 MiB` on disk) | **100%** | — |

**Empirical stripping experiment** (tested with a real copied binary and empty `ZIG_GLOBAL_CACHE_DIR`):
1. Removing `lib/std` completely fails at startup: `error: unable to find zig installation directory '.../zig': FileNotFound` (Zig locates its lib root by probing `lib/std/std.zig`).
2. Replacing `lib/std` with an empty `lib/std/std.zig` stub passes startup, then fails on first link requiring compiler runtime helpers (`undefined symbol: __divti3`, `__ubsan_handle_divrem_overflow`) because `compiler_rt` and `ubsan_rt` are compiled from Zig sources that import `std`.
3. Keeping `lib/std`, `lib/compiler_rt`, `lib/include`, `lib/libcxx*`, `lib/libunwind`, and Linux-x86_64 glibc headers while deleting all non-Linux libc headers (`mingw`, `any-windows-any`, `darwin`, `musl`, `wasi`, other arches), `doc`, `lib/docs`, `lib/tsan`, `lib/fuzzer`, and `lib/compiler` produced a working Linux-x86_64 C/C++ subset:
   - Extracted: **`202.52 MiB`** (`212,360,765 B`, saving `94.21 MiB` / `-31.7%`).
   - Compressed `.tar.xz`: **`39.43 MiB`** (`41,341,476 B`, saving only **`7.38 MiB`** / `-15.8%` vs official `46.81 MiB`).

**Takeaway:** Because the monolithic `157 MiB` `zig` binary dominates compressed transfer size, repacking a custom stripped archive saves only ~7.4 MiB download while sacrificing official ziglang.org hosting, pinned upstream SHA-256 verification, and cross-compilation support. **Fetch official Zig archives lazily on demand (`haxeon setup zig` / `ToolchainProvider`) rather than bundling inside the core Haxeon release archive or maintaining custom repacks.**

---

## 2. Test 1 — Linux Full-Stack Empirical Results

All timings were collected on the same machine (`Ubuntu 24.04`, `x86_64`, `JOBS=3`, `CMAKE_BUILD_PARALLEL_LEVEL=3`, `CCACHE_DISABLE=1`, `HAXEON_COMPILER_SERVER=0`).

### 2.1 Component Matrix (`vendor/hashlink` + Haxeon Runtime + NativeKit + AOT Apps)

| Target / Suite | Toolchain | Configure | Cold Build | Warm Build (1-file) | Test Result | Max GLIBC / C++ ABI |
| --- | --- | ---: | ---: | ---: | --- | --- |
| Pinned `libffi` (autotools + ASM) | `zig cc` (`gnu.2.28`) | — | ~9 s | — | Built & linked | `<= GLIBC_2.28` |
| `haxeon-native` (202 targets: VM, runtime, BLAKE3 ASM, shader tool, CLI, native tests) | `zig cc`/`c++` (`gnu.2.29`) | **0.85 s** | **14.33 s** | **1.73 s** (0.08 s no-op) | **17/17** native tests PASS; CLI compiles self | `hl`/`haxeon`: **`GLIBC_2.29`**; `nkgpu-shaders`: **`GLIBC_2.16`**, **no `libstdc++`** |
| `haxeon-native` (202 targets, baseline) | System GCC 13.3.0 | 0.46 s | 15.00 s | 1.81 s (0.06 s no-op) | Baseline | `hl`/`haxeon`: `GLIBC_2.38`; `nkgpu-shaders`: `GLIBC_2.38` + `GLIBCXX_3.4.32` |
| `vendor/nativekit` (311 targets: Core, GTK3, GPU/Sokol, Canvas, HarfBuzz, Skribidi, tests) | `zig cc`/`c++` (native) | **1.68 s** | **66.75 s** | — | **71/71** runnable tests PASS under `xvfb-run -a` (1 skipped `uinput`; #35 passed 3/3 standalone) | `GLIBC_2.38`, **no `libstdc++`** |
| `vendor/nativekit` (`libnativekit.so` only) | `zig cc`/`c++` (`gnu.2.29` + `-idirafter /usr/include`) | 0.60 s | ~20 s | — | Linked cleanly | **`GLIBC_2.17`**, **no `libstdc++`** |
| Console AOT: `tests/perf/small-project` (37 C + 3 SDK C) | `zig cc` (`gnu.2.29`) | **0.17 s** | **1.60 s** | **0.25 s** | PASS (`rc=0`, identical output) | **`GLIBC_2.29`** |
| Console AOT: `tests/perf/small-project` | `zig cc` (native) | 0.22 s | 1.48 s | 0.16 s | PASS (`rc=0`) | `GLIBC_2.38` |
| Console AOT: `tests/perf/small-project` | System GCC 13.3.0 | 0.14 s | 1.46 s | 0.13 s | PASS (`rc=0`) | `GLIBC_2.38` |
| Console AOT: `tests/perf/small-project` | System Clang 18.1.3 | 0.17 s | 1.32 s | 0.11 s | PASS (`rc=0`) | `GLIBC_2.38` |
| Desktop GUI AOT: `packages/ui/examples/ui_showcase` (602 targets: 459 C + NativeKit + GPU + Canvas + UI + host) | `zig cc`/`c++` (native + wrapper) | — | **117.29 s** (incl. Haxe->C) | — | **`--ui-smoke-test` PASS** (30 frames, `rc=0`); **`--smoke-test` PASS** (286 cmds, `rc=0`) | `GLIBC_2.38`, **zero `libstdc++` across all 6 binaries/libs** |

### 2.2 Output Binary Sizes (Unstripped vs Stripped)

| Artifact | `zig cc`/`c++` Raw | `zig cc`/`c++` Stripped | System GCC 13.3 Raw | System GCC 13.3 Stripped | Notes |
| --- | ---: | ---: | ---: | ---: | --- |
| `sdk/bin/hl` | `7,782,968 B` (7.42 MiB) | **`1,962,376 B` (1.87 MiB)** | `2,678,784 B` (2.55 MiB) | `2,322,968 B` (2.22 MiB) | Zig stripped is **15.5% smaller** than GCC |
| `sdk/bin/haxeon` | `7,788,184 B` (7.43 MiB) | **`1,962,344 B` (1.87 MiB)** | `2,678,936 B` (2.55 MiB) | `2,322,968 B` (2.22 MiB) | Zig stripped is **15.5% smaller** than GCC |
| `sdk/bin/nkgpu-shaders` (C++) | `12,529,624 B` (11.95 MiB) | `914,008 B` (893 KiB) | `371,040 B` (362 KiB) | `317,752 B` (310 KiB) | +596 KiB for static `libc++`/`libc++abi`/`libunwind` (drops `libstdc++.so.6`) |
| `perf-small-project` (AOT) | `3,922,344 B` (3.74 MiB) | `.text` = **`1,259,446 B`** | `2,597,096 B` (2.48 MiB) | `.text` = `1,521,456 B` | Zig `.text` is **17.2% smaller**; +1.64 MiB compressed `.debug_*` came from default `-g` in `libhl-aot.a` |
| `ui_showcase` app `.so` total (4 libs) | `56.93 MiB` | **`5.24 MiB`** | — | — | `libnativekit` 1.54 MiB, `canvas` 2.41 MiB, `gpu` 579 KiB, `ui` 490 KiB |
| `haxeon-ui-showcase` (AOT exe) | `18,338,256 B` (17.49 MiB) | `14,507,296 B` (13.84 MiB) | — | — | Includes 459 AOT modules + compressed DWARF stack info |

### 2.3 Exact Linux Quirks & Minimal Workarounds Discovered

1. **CMake `-Xlinker` / `--push-state` Rejection (Blocker without workaround):**
   - CMake 3.30 expands `LINKER:...` and `$<LINK_LIBRARY:WHOLE_ARCHIVE,...>` for Clang on Linux to `-Xlinker --push-state -Xlinker --whole-archive <lib> -Xlinker --pop-state` and `-Xlinker --version-script=...`.
   - `zig cc` / `zig c++` rejects `-Xlinker` arguments and `--push-state` / `--pop-state` (`error: unsupported linker arg: --push-state`, `error: unsupported linker arg: --whole-archive`, `error: unsupported linker arg: --version-script=...`).
   - **Minimal workaround (recommended):** Normalize `-Xlinker <arg>` -> `-Wl,<arg>` (dropping `--push-state` and mapping `--pop-state` -> `-Wl,--no-whole-archive`) directly inside the `zig-cc` / `zig-cxx` wrapper scripts (or set `CMAKE_{C,CXX}_LINKER_WRAPPER_FLAG="-Wl,"` and `CMAKE_LINK_LIBRARY_USING_WHOLE_ARCHIVE` in a toolchain include). Normalizing in the wrapper makes **every** CMake project—including root `CMakeLists.txt`, `vendor/nativekit`, and third-party native packages—work unmodified and eliminates the brittle `zig-cc(\.cmd)?$` regex in `cmake/sdk/HaxeonApp.cmake`.
2. **GLIBC 2.28 vs 2.29 Floor (`native/runtime/child_processes.c:1107`):**
   - Targeting `-target x86_64-linux-gnu.2.28` compiled all 124 runtime/HashLink objects cleanly, then failed linking with `undefined symbol: posix_spawn_file_actions_addchdir_np` (introduced in GLIBC 2.29).
   - **Minimal workaround:** Either pin Linux releases to `x86_64-linux-gnu.2.29` (Ubuntu 20.04+, Debian 11+, RHEL 9+), or extend the existing Android `dlsym(RTLD_DEFAULT, "posix_spawn_file_actions_addchdir_np")` path in `native/runtime/child_processes.c:1100` to `#if (defined(__ANDROID__) && __ANDROID_API__ < 34) || (defined(__GLIBC__) && (__GLIBC__ == 2 && __GLIBC_MINOR__ < 29))` to reach **`GLIBC_2.28`** (RHEL 8 / Debian 10).
3. **Cross-Target Mode Disables `/usr/include` Search:**
   - Passing `-target x86_64-linux-gnu.2.29` disables Zig's native host sysroot detection, so non-libc system headers (`<X11/Xlib.h>`, GTK3, OpenGL) are not found automatically.
   - **Minimal workaround:** Append `-idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu -L/usr/lib/x86_64-linux-gnu` (never `-isystem /usr/include`, which would shadow Zig's pinned glibc headers). Verified on `libnativekit.so`: resolves GTK3/OpenGL cleanly while keeping max symbol version at **`GLIBC_2.17`**.
4. **Default Full DWARF Debug Info (`-g`) in Release Builds:**
   - Unlike GCC and system Clang, `zig cc` emits full DWARF debug info by default even with `-O2`/`-O3 -DNDEBUG`, inflating Release binaries and `.so` files by 4x–11x (and carrying +1.64 MiB of compressed `libhl-aot.a` DWARF into every AOT executable).
   - **Minimal workaround:** Pass `-g0` in `CMAKE_{C,CXX}_FLAGS_RELEASE` for non-AOT Release targets (VM, SDK static libs, NativeKit `.so`s) while keeping `-g1` on AOT generated C modules where `hlc_stack.c` reads line tables.
5. **Default UBSan at `-O0`:**
   - `zig cc` enables `-fsanitize=undefined` implicitly when optimization is off (`-O0` / omitted). Under `-O2`/`-O3` (Release) UBSan is disabled automatically (verified: zero `ubsan` symbols in `hl`). For Debug / `DEVELOPMENT` AOT builds (`-O0`), pass `-fno-sanitize=undefined` if unexpected traps appear in C code relying on benign UB (e.g., HashLink's `jit_x86_64.c` signed shifts).
6. **Non-fatal Clang 19 Warnings:**
   - `-Wnullability-completeness` in `vendor/nativekit/include/nativekit.h` / `nativekit_graphics.h` (pre-existing Clang warning), `-Wshift-negative-value` / `-Wswitch` in `vendor/hashlink/src/jit_x86_64.c`, `-Wunsequenced` in `jit_dump.c`, `-Wc++20-extensions` in `shader_driver.cpp`. None broke compilation.

---

## 3. Test 2 — Windows Cross-Compile & ABI Feasibility (`x86_64-windows-gnu`)

### 3.1 Cross-Compilation Results from Linux (`zig cc` / `zig c++ -target x86_64-windows-gnu`)

| Slice | Result | Exact Findings |
| --- | --- | --- |
| **Haxeon Runtime + AOT + App + BLAKE3** (`native/runtime/*.c`, `native/aot/*.c`, `native/app/*.c`, `native/watch/watch.c`, `vendor/blake3/*.c`) | **36/36 compiled** | Zero errors. C11 `<stdatomic.h>`, Win32 `bcrypt.h`, `dbghelp.h`, `winsock2.h`, directory watcher all compile cleanly against Zig's bundled mingw-w64 headers. |
| **HashLink Core + Std + PCRE2 + LZ4 + zlib** | **43/43 core+std compiled** (+ PCRE2/LZ4/zlib) | Zero errors (needs `-DPCRE2_STATIC` so `regexp.c` avoids `LNK4217` dllimport warnings). |
| **NativeKit Core C++20** (10 representative TUs, `-std=c++20 -fno-exceptions`) | **10/10 compiled** | Zero errors against Zig's bundled LLVM `libc++`. |
| **NativeKit GPU / Sokol D3D11** (`adapter.cpp` + `sokol/*`) | **4/4 compiled** | Zero errors. Zig bundles `d3d11.h`, `d3d11_1.h`, `dxgi.h`, `dxgi1_4.h`, `d3dcompiler.h`, `dwmapi.h`, `shobjidl.h`, `xinput.h`, `unknwn.h`, `uiautomation.h`. |
| **NativeKit Windows Win32 Backend** (`vendor/nativekit/src/windows/*.cpp`) | **4/6 compiled** | Only 2 trivial issues: (1) `nativekit_win.cpp:1697` `constexpr std::size_t max_chars = std::size(icon.szTip) - 1;` rejected by Clang 19 on reference parameter `icon` -> fix: `sizeof(icon.szTip) / sizeof(icon.szTip[0]) - 1`; (2) `nativekit_win_accessibility.cpp:10-11` `#include <Unknwn.h>` / `<UIAutomation.h>` fails on case-sensitive Linux hosts (succeeds on Windows NTFS) -> fix: lowercase `<unknwn.h>` / `<uiautomation.h>`. Note: `WebView2.h` is not bundled in mingw-w64 (needs `NK_ENABLE_WEBVIEW2=OFF` or vendored header). |
| **Full Windows AOT Executable Cross-Link** (`perf-small-project.exe`, 143 COFF objects) | **Linked (`rc=0`)** | `PE32+ executable (console) x86-64`: **`1,931,776 B` (1.84 MiB)** raw, **`1,790,464 B` (1.71 MiB)** stripped (`-s`). Includes `.pdata` SEH unwind table (`46 KiB`). |
| **C++ DLL + C EXE Probe** (both `-fno-exceptions` and exceptions enabled) | **Linked (`rc=0`)** | `nk_noexc.dll` = `336 KiB`, `nk_exc.dll` = `340 KiB`, `host.exe` = `175 KiB`. |

### 3.2 PE Import Table, CRT, Exception, and `setjmp` ABI Audit

Inspecting the linked `perf-small-project.exe`, `nk_noexc.dll`, and `nk_exc.dll` with `objdump -p`:

- **CRT Flavor = Windows UCRT (NOT legacy `msvcrt.dll`):**
  Zig 0.14.1's `x86_64-windows-gnu` defaults to `_WIN32_WINNT=0x0a00` (Windows 10+) and links against the **Universal C Runtime** (`api-ms-win-crt-heap-l1-1-0.dll`, `api-ms-win-crt-runtime-l1-1-0.dll`, `api-ms-win-crt-stdio-l1-1-0.dll`, `api-ms-win-crt-string-l1-1-0.dll`, etc.), which is an inbox OS component on every Windows 10/11 system.
- **Zero Non-OS Runtime DLLs:**
  `perf-small-project.exe` imports **only** `KERNEL32.dll`, `ADVAPI32.dll`, `USER32.dll`, `WINMM.dll`, `WS2_32.dll`, `bcrypt.dll`, `dbghelp.dll`, and `api-ms-win-crt-*.dll`. Neither C nor C++ binaries import `VCRUNTIME140.dll`, `MSVCP140.dll`, `libstdc++-6.dll`, `libgcc_s_seh-1.dll`, or `libwinpthread-1.dll` (Zig statically links LLVM `libc++`, `libc++abi`, and SEH `libunwind` into each binary/DLL).
- **SEH & `hl_trap` (`setjmp`/`longjmp`) ABI:**
  - `#define __SEH__ 1` is active; `.pdata` Windows x64 SEH unwind tables are emitted.
  - `sizeof(jmp_buf) == 256` matches MSVC x64, and `setjmp(b)` expands to `__intrinsic_setjmpex((b), __builtin_frame_address(0))`.
- **AOT Stack Trace Debug Format Quirk (`native/aot/hlc_stack.c`):**
  - `hlc_stack.c:39` selects `HLC_STACK_PE` (DWARF `.debug_line` inside the PE) whenever `_WIN32 && __GNUC__` are defined.
  - **Empirical finding:** `zig cc -target x86_64-windows-gnu -O2 -g1` emits a CodeView `.pdb` beside the `.exe` and **omits** `.debug_line` from the PE! Passing **`-gdwarf`** emits `.debug_abbrev`, `.debug_info`, `.debug_line`, and `.debug_str` into the PE (satisfying `HLC_STACK_PE`), or `hlc_stack.c` can be extended to fall back to `HLC_STACK_PDB` (`dbghelp.dll`) when a `.pdb` is present.

### 3.3 Why NOT to Mix `x86_64-windows-gnu` with MSVC vs Full-Stack GNU vs `clang-cl`

| Dimension | Option A: Full-Stack `windows-x86_64-gnu` (`zig cc`) | Option B: Mixed GNU Packages + MSVC VM/SDK | Option C: `clang-cl` (`windows-x86_64-msvc`) |
| --- | --- | --- | --- |
| **VS Build Tools required?** | **No** (zero MSVC install) | Yes (or broken for AOT) | **Yes** (WinSDK/UCRT headers are not redistributable) |
| **VC++ Redist required by end users?** | **No** (inbox UCRT only) | Yes (`VCRUNTIME140.dll`) | Yes (`VCRUNTIME140.dll`) |
| **Static SDK archives (`libhl-aot`, `libhaxeon-app`)** | Consistent (`lib/windows-x86_64-gnu/lib*.a`) | **Broken**: `HaxeonConfig.cmake` rejects mismatch; MSVC `.lib` references `/MD` + `__security_cookie` + `__C_specific_handler` | Works only with external WinSDK |
| **C++ ABI across libraries** | Consistent (Itanium `libc++` + C ABI boundaries) | **Broken** if any C++ type/allocator/exception crosses DLL boundary; even with `extern "C"`, separate heaps/errno/locale risks | Consistent (MSVC ABI) |
| **`libffi` status** | Needs GNU/GAS `win64_intel.S` CMake rule (currently MSVC+`ml64` only in `cmake/libffi/CMakeLists.txt`), or vanishes with ADR 0017 | Blocked | Works with MSVC/MASM |
| **WebView2 & Windows PDBs** | `WebView2.h` must be vendored or optional; emits `.pdb` (default) or DWARF (`-gdwarf`) | Divergent PDB vs DWARF | Native |

**Verdict for Windows:** Never mix GNU and MSVC artifacts. To eliminate the Visual Studio Build Tools prerequisite on Windows, ship a full-stack **`windows-x86_64-gnu`** target (building `hl.exe`, `haxeon.exe`, `lib/windows-x86_64-gnu/libhl*.a`, NativeKit, and AOT executables consistently with `zig cc`/`zig c++`), either as an additional ABI directory inside the Windows SDK or as the default Windows SDK toolchain once `libffi` (or ADR 0017), the 2 NativeKit Win32 fixes, and Windows CI tests are green.

---

## 4. Pluggable `ToolchainProvider` Architecture & Gaps in Existing Wiring

### 4.1 Audit of Existing Zig Wiring (Commit `3f9cd62`)

Haxeon already has `cmake/haxeon-zig-toolchain.cmake` and `src/build/native/ZigToolchain.hx`, but testing revealed **seven concrete gaps** before it can serve as a first-class bundled/lazy toolchain:

1. **Missing call sites:** `src/build/native/ConsoleProgram.hx` (console AOT release builds) and `src/cli/AppRunner.hx` (desktop app runners) never consult `ZigToolchain`; only `AotBuild.hx` and `NativeCMakeProvider.hx` do.
2. **Windows Ninja precedence bug:** `src/build/native/NativeCMakeProvider.hx:435` checks `if (windowsNinja)` (`-DCMAKE_C_COMPILER=cl`) *before* `else if (ZigToolchain.isRequestedByEnv())`, preventing Zig from ever being selected on Windows when Ninja is installed.
3. **Native cache key collision:** `src/build/native/NativeCache.hx:131` (`toolchainEnvVars`) hashes `CC`/`CXX`/`CFLAGS`/MSVC env vars, but does **not** include `HAXEON_TOOLCHAIN` or `HAXEON_ZIG_HOME` (or a provider identity string). Toggling `HAXEON_TOOLCHAIN=zig` can reuse a tree configured with GCC/MSVC.
4. **`-Xlinker` / `--push-state` wrapper gap:** The shell wrappers generated by `cmake/haxeon-zig-toolchain.cmake` and `ZigToolchain.hx` forward arguments verbatim, which fails on root `CMakeLists.txt` (`haxeon`), `vendor/nativekit` (`--version-script`), and any CMake target using `LINKER:` or `$<LINK_LIBRARY:WHOLE_ARCHIVE,...>`.
5. **Default `-g` Release bloat:** Nothing passes `-g0` for Release non-AOT builds under Zig, causing 4x–11x larger `.so` and SDK archive files.
6. **Windows `libffi` & `hlc_stack.c` DWARF/PDB gap:** `cmake/haxeon-ffi.cmake` routes all non-MSVC `WIN32` builds into `build_pinned_libffi_msvc` (which fails on `if(NOT MSVC)`), and Windows `zig cc` AOT builds need `-gdwarf` (or PDB support in `hlc_stack.c`).
7. **No lazy auto-provisioning or `doctor` fallback:** `haxeon doctor` does not suggest `haxeon setup zig`, and builds fail rather than lazily downloading Zig when no system compiler exists.

### 4.2 Proposed `ToolchainProvider` Design

Introduce a single `build.native.ToolchainProvider` (replacing scattered `cl`/`clang-cl`/`ZigToolchain` checks across `NativeCMakeProvider`, `ConsoleProgram`, `AppRunner`, `AotBuild`, and `CliDoctor`):

```haxe
enum ToolchainKind {
    System;     // Host GCC / Clang / Xcode CLT / MSVC on PATH or VS dev env
    Zig;        // Pinned lazy-downloaded Zig C/C++ toolchain
    AndroidNdk; // Pinned Android NDK (existing haxeon setup android)
    Emscripten; // Web host toolchain
}

typedef ResolvedToolchain = {
    final kind:ToolchainKind;
    final id:String;                    // Enters NativeCache.treeRoot & toolchainProbe hash (e.g. "zig-0.14.1-linux-x86_64-gnu.2.29")
    final targetTriple:String;          // Matches SDK lib/<target> (e.g. "linux-x86_64-gnu", "windows-x86_64-gnu")
    final cmakeArgs:Array<String>;      // -DCMAKE_C_COMPILER=..., -DCMAKE_CXX_COMPILER=..., -DCMAKE_AR=..., -DCMAKE_RANLIB=...
    final env:Map<String, String>;      // Optional ZIG_GLOBAL_CACHE_DIR under UserCache
}
```

**Resolution order (for desktop Linux and Windows hosts):**
1. Explicit override: `HAXEON_TOOLCHAIN=zig|system|msvc` (or `--toolchain=...`), or explicit `CC`/`CXX` env vars -> honor directly.
2. SDK ABI match: On Windows, match the available `lib/windows-<arch>-<abi>` directory in the active SDK (preferring `windows-x86_64-gnu` + Zig when `msvc` is absent or no VS Build Tools are installed).
3. Lazy download (`ensureInstalled`): When `Zig` is selected (explicitly or as automatic fallback when no system C/C++ compiler is found on Linux/Windows) and `<cache>/toolchains/zig-<version>/` is absent, run `cmake -P <sdk>/cmake/haxeon-zig-toolchain.cmake` under a cross-process file lock (`cmake/haxeon-locked.cmake`), verify the pinned SHA-256, and generate the `-Xlinker`-normalizing wrapper scripts.
4. Shared cache location: Install lazy-downloaded Zig into `UserCache.directory("toolchains/zig-" + VERSION)` for release SDKs (read-only install dir) and `.tools/zig` for checkouts, keeping `ZIG_GLOBAL_CACHE_DIR` in `UserCache.directory("zig-cache")` so `compiler_rt`/`libc++` are compiled once per machine across all projects.
5. Wrapper behavior:
   - Translate `-Xlinker <arg>` -> `-Wl,<arg>`, drop `--push-state`, map `--pop-state` -> `-Wl,--no-whole-archive`.
   - On Linux release SDK builds, support an opt-in glibc floor (`-target x86_64-linux-gnu.2.29 -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu -L/usr/lib/x86_64-linux-gnu`) for portable binaries.
   - Pass `-g0` for non-AOT Release C/C++ builds (keeping `-g1` / `-gdwarf` for AOT generated C).

---

## 5. Reproduction Commands

```bash
# 1. Fetch pinned Zig 0.14.1 and generate wrappers (into .tools/zig)
cmake -P cmake/haxeon-zig-toolchain.cmake

# 2. Build pinned static libffi with zig cc (glibc 2.28 floor)
#    (using wrapper: exec zig cc -target x86_64-linux-gnu.2.28 "$@")
CC=$PWD/.tools/zig/bin/zig-cc-gnu228 AR=$PWD/.tools/zig/bin/zig-ar RANLIB=$PWD/.tools/zig/bin/zig-ranlib \
  cmake -DROOT=$PWD -DINSTALL=$PWD/.tools/libffi-static -P .tools/build-libffi.cmake

# 3. Build full Haxeon VM + runtime + SDK + native tests with zig cc (glibc 2.29 floor)
#    (with CMAKE_C/CXX_LINKER_WRAPPER_FLAG="-Wl," and WHOLE_ARCHIVE override)
CCACHE_DISABLE=1 HAXEON_COMPILER_SERVER=0 CMAKE_BUILD_PARALLEL_LEVEL=3 \
  cmake -S . -B out/cmake/zig-linux -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=$PWD/.tools/zig/bin/zig-cc-gnu229 \
    -DCMAKE_CXX_COMPILER=$PWD/.tools/zig/bin/zig-cxx-gnu229 \
    -DCMAKE_AR=$PWD/.tools/zig/bin/zig-ar -DCMAKE_RANLIB=$PWD/.tools/zig/bin/zig-ranlib \
    -DCMAKE_PROJECT_INCLUDE=$PWD/.tools/zig/zig-cmake-overrides.cmake
cmake --build out/cmake/zig-linux --target haxeon-native --parallel 3

# 4. Build NativeKit (Core + GPU + Canvas + tests) and run tests under Xvfb
CCACHE_DISABLE=1 CMAKE_BUILD_PARALLEL_LEVEL=3 \
  cmake -S vendor/nativekit -B out/cmake/zig-nativekit -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=$PWD/.tools/zig/bin/zig-cc -DCMAKE_CXX_COMPILER=$PWD/.tools/zig/bin/zig-cxx \
    -DCMAKE_AR=$PWD/.tools/zig/bin/zig-ar -DCMAKE_RANLIB=$PWD/.tools/zig/bin/zig-ranlib \
    -DCMAKE_PROJECT_INCLUDE=$PWD/.tools/zig/zig-cmake-overrides.cmake \
    -DNK_BUILD_GPU=ON -DNK_BUILD_CANVAS=ON -DNK_BUILD_TESTS=ON -DNK_BUILD_EXAMPLES=OFF
cmake --build out/cmake/zig-nativekit --parallel 3
xvfb-run -a ctest --test-dir out/cmake/zig-nativekit --output-on-failure -j3

# 5. Build and smoke-test ui_showcase AOT release desktop app with -Xlinker-normalizing wrappers
CC=$PWD/.tools/zig/bin/zig-cc-cmake CXX=$PWD/.tools/zig/bin/zig-cxx-cmake \
AR=$PWD/.tools/zig/bin/zig-ar RANLIB=$PWD/.tools/zig/bin/zig-ranlib \
CCACHE_DISABLE=1 HAXEON_COMPILER_SERVER=0 CMAKE_BUILD_PARALLEL_LEVEL=3 \
  ./out/cmake/zig-linux/sdk/bin/haxeon build \
    --project packages/ui/examples/ui_showcase --build-mode release --build-dir out/cmake/zig-aot-ui
xvfb-run -a ./out/cmake/zig-aot-ui/linux/app/haxeon-ui-showcase --ui-smoke-test
xvfb-run -a ./out/cmake/zig-aot-ui/linux/app/haxeon-ui-showcase --smoke-test
```

## 6. Recommended Next Implementation Steps

1. **Wrapper & CMake cleanup (Linux ready immediately):** Update `cmake/haxeon-zig-toolchain.cmake` and `src/build/native/ZigToolchain.hx` to normalize `-Xlinker` / `--push-state` / `--pop-state` in the wrappers, add `-g0` for non-AOT Release builds, and remove the filename regex workaround in `cmake/sdk/HaxeonApp.cmake`.
2. **Unify `ToolchainProvider`:** Wire `ToolchainProvider` into `NativeCMakeProvider`, `ConsoleProgram`, `AppRunner`, `AotBuild`, `NativeCache` (cache key!), and `haxeon doctor`, enabling lazy download on first native build when no host compiler is detected.
3. **GLIBC 2.28 floor (optional 3-line patch):** Extend the `dlsym` lookup for `posix_spawn_file_actions_addchdir_np` in `native/runtime/child_processes.c` to glibc `< 2.29` so Linux release builds can pin `-target x86_64-linux-gnu.2.28`.
4. **Windows `windows-x86_64-gnu` rollout (staged):**
   - Land the 2 one-line NativeKit Win32 portability fixes (`nativekit_win.cpp:1697` and lowercase `#include` in `nativekit_win_accessibility.cpp`).
   - Add a `zig cc` GAS/MinGW `libffi` path in `cmake/libffi.cmake` (or wait for ADR 0017 to remove `libffi`).
   - Pass `-gdwarf` for Windows GNU AOT builds (or enable PDB lookup in `hlc_stack.c` for Clang-GNU).
   - Add a Windows `zig cc` CI job building `haxeon-native` + NativeKit + `ui_showcase` AOT and verifying zero VS Build Tools / VC++ Redist dependencies.
