# What the build that makes Haxeon's SDK (the checkout's CMakeLists.txt) and the builds that use it (HaxeonConfig.cmake) must
# agree on: how the target a build is for is named, and how a program links the VM. It is part of the SDK, beside
# HaxeonConfig.cmake.
#
#   haxeon_target_architecture(<out>)                x86_64, arm64 or x86, or the processor's own name for another
#   haxeon_target_triple(<out>)                      the name of lib/<target>, as platform.Target spells it: OS-ARCH-ABI, or
#                                                    macos-ARCH and android-ARCH
#   haxeon_link_whole_archive(<target> <library>)    links every object of the static library target <library>
#
#   HAXEON_C_MODULE_OPTIONS       the C flags of a program compiled ahead of time, for a release build
#   HAXEON_C_MODULE_FULL_DEBUG_OPTIONS  the same for a development or an optimized-debug build, with full debug information
#
#   HAXEON_VM_SYSTEM_LIBRARIES    the system libraries the VM and the runtime compiled into it use
#   HAXEON_MAIN_STACK_OPTIONS     link options that give a program's main thread an 8 MB stack

# The processor is the one the compiler builds for, which CMAKE_SYSTEM_PROCESSOR does not say everywhere: on macOS it is the
# machine's while CMAKE_OSX_ARCHITECTURES chooses another, and with MSVC the developer environment chooses it. A macOS build
# for several architectures at once is `universal`, which no SDK has libraries for.
function(haxeon_target_architecture out)
  set(_arch "")
  if(ANDROID AND ANDROID_ABI)
    set(_arch "${ANDROID_ABI}")
  elseif(APPLE AND CMAKE_OSX_ARCHITECTURES)
    set(_arch "${CMAKE_OSX_ARCHITECTURES}")
    list(REMOVE_DUPLICATES _arch)
    list(LENGTH _arch _count)
    if(_count GREATER 1)
      set(_arch universal)
    endif()
  elseif(CMAKE_C_COMPILER_ARCHITECTURE_ID)
    list(GET CMAKE_C_COMPILER_ARCHITECTURE_ID 0 _arch)
  endif()
  if(NOT _arch)
    set(_arch "${CMAKE_SYSTEM_PROCESSOR}")
  endif()
  string(TOLOWER "${_arch}" _arch)
  if(_arch MATCHES "^(amd64|x86_64|x64)$")
    set(_arch x86_64)
  elseif(_arch MATCHES "^(aarch64|arm64|arm64-v8a)$")
    set(_arch arm64)
  elseif(_arch MATCHES "^(x86|i[3-6]86)$")
    set(_arch x86)
  endif()
  set(${out} "${_arch}" PARENT_SCOPE)
endfunction()

function(haxeon_target_triple out)
  haxeon_target_architecture(_arch)
  if(ANDROID)
    set(_triple "android-${_arch}")
  elseif(WIN32 AND MSVC)
    set(_triple "windows-${_arch}-msvc")
  elseif(WIN32)
    set(_triple "windows-${_arch}-gnu")
  elseif(APPLE)
    set(_triple "macos-${_arch}")
  else()
    set(_triple "linux-${_arch}-gnu")
  endif()
  set(${out} "${_triple}" PARENT_SCOPE)
endfunction()

# Natives and the VM's API are found by name in the running program, so the linker must drop nothing of the library. Zig's
# linker driver rejects the -Xlinker --push-state that CMake's WHOLE_ARCHIVE feature writes for Clang; -Wl, it takes.
function(haxeon_link_whole_archive target library)
  if(CMAKE_C_COMPILER MATCHES "zig-cc(\\.cmd)?$" AND NOT APPLE AND NOT MSVC)
    target_link_libraries(${target} PRIVATE -Wl,--whole-archive ${library} -Wl,--no-whole-archive)
  else()
    target_link_libraries(${target} PRIVATE "$<LINK_LIBRARY:WHOLE_ARCHIVE,${library}>")
  endif()
endfunction()

if(WIN32)
  set(HAXEON_VM_SYSTEM_LIBRARIES advapi32 bcrypt ws2_32 user32 winmm dbghelp dxguid)
elseif(APPLE)
  # The runtime's directory watcher uses FSEvents (native/watch/watch.c).
  set(HAXEON_VM_SYSTEM_LIBRARIES ${CMAKE_DL_LIBS} m pthread "-framework CoreServices")
else()
  set(HAXEON_VM_SYSTEM_LIBRARIES ${CMAKE_DL_LIBS} m pthread)
endif()

# The main thread of a program that runs Haxe code gets the 8 MB stack Linux and macOS give it. Windows reserves only what the
# executable's header asks for, 1 MB by default, and the compiler's recursion (typing an initializer forces the fields it
# reads, each in a nested typing) overflows that on inputs the other platforms compile.
set(HAXEON_MAIN_STACK_OPTIONS)
if(MSVC)
  set(HAXEON_MAIN_STACK_OPTIONS /STACK:8388608)
elseif(WIN32)
  set(HAXEON_MAIN_STACK_OPTIONS -Wl,--stack,8388608)
endif()

# The flags generated C, and the SDK's sources compiled with it, are compiled with (docs/design/AOT_BACKEND.md, "Debug
# information" and "Building the C"), in a release build: wrapping arithmetic, no type-based aliasing and no sibling calls,
# which the stack capture relies on (a jump leaves no frame to restore); no cross-jumping where the compiler has the flag, which would merge identical
# calls of different Haxe lines and lose their inlined frames (clang has no such flag: hlc_prelude.h declares the functions
# nomerge for it); line tables and inline records for the stack traces (-g1, CodeView in each object with MSVC) but not the
# variables and types a debugger shows; generated functions not exported; the generated code's warnings off. No floating-point
# contraction: GCC's GNU C fuses `a*b + c` into one rounding wherever the target has FMA (arm64, x86-64-v3), even across
# statements, and the JIT rounds twice. No math errno: Haxeon's math functions never read C `errno`, so GCC and Clang can emit
# single IEEE-754 instructions like `sqrtsd` instead of branching to `sqrt@PLT` on negative inputs (keeping exact NaN/-0/Inf).
# With GCC, no SLP vectorization and, on AArch64, fewer load pairs: both join neighbouring fields into one wider load, which
# can span fields that separate stores have just written. Such a load cannot take them from the store buffer and waits for
# them to reach memory; code that updates the fields of the same objects over and over (nbody) pays that on every pass.
# Clang keeps its loads matching its stores there.
if(MSVC)
  set(HAXEON_C_MODULE_OPTIONS /Z7 /w)
  if(CMAKE_C_COMPILER_ID STREQUAL "Clang")
    list(APPEND HAXEON_C_MODULE_OPTIONS -gline-tables-only /clang:-fwrapv /clang:-fno-strict-aliasing
      /clang:-fno-optimize-sibling-calls /clang:-ffp-contract=off /clang:-fno-math-errno)
  endif()
else()
  set(HAXEON_C_MODULE_OPTIONS -g1 -fwrapv -fno-strict-aliasing -fno-optimize-sibling-calls -ffp-contract=off
    -fno-math-errno -fvisibility=hidden -w)
  # By compiler rather than by trying it, which every fresh build tree of a program would pay for.
  if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
    list(APPEND HAXEON_C_MODULE_OPTIONS -fno-crossjumping -fno-tree-slp-vectorize)
    # AArch64: the scheduler step that forms ldp/stp pairs (see "load pairs" above).
    haxeon_target_architecture(_haxeon_c_architecture)
    if(_haxeon_c_architecture STREQUAL "arm64")
      list(APPEND HAXEON_C_MODULE_OPTIONS -fno-schedule-fusion)
    endif()
  endif()
endif()

# A development or optimized-debug build takes these instead, never both. They differ only in the debug information, which
# is all of it, the variables and types a debugger shows (docs/adr/0026):
#
#   tools             release                    development, optimized-debug
#   GCC, Clang, Zig   -g1                        -g
#   clang-cl          /Z7 -gline-tables-only     /Z7
#   MSVC cl           /Z7                        /Z7
#
# /Z7 is full by itself: only -gline-tables-only reduces it. NativeCompilerSpec.aotModuleFlags says the same for the builds
# that do not run CMake.
set(HAXEON_C_MODULE_FULL_DEBUG_OPTIONS ${HAXEON_C_MODULE_OPTIONS})
list(TRANSFORM HAXEON_C_MODULE_FULL_DEBUG_OPTIONS REPLACE "^-g1$" "-g")
list(REMOVE_ITEM HAXEON_C_MODULE_FULL_DEBUG_OPTIONS -gline-tables-only)
