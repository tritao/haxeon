cmake_minimum_required(VERSION 3.24)

project(haxeon_native LANGUAGES C CXX)

# The sampling profiler walks native stacks along frame pointers; the runtime and the other native targets keep them,
# as the native packages Haxeon builds do.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/haxeon-frame-pointers.cmake")
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/haxeon-glob.cmake")
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/haxeon-stage.cmake")
# The target's name, whole archives, and what linking the VM needs, as the SDK's CMake package has them.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/sdk/HaxeonTarget.cmake")

# Keep the CRT choice explicit for every MSVC-compatible compiler. This makes
# the Release and Debug presets use the matching dynamic CRT (/MD and /MDd)
# instead of inheriting an undocumented toolchain default.
if(MSVC AND NOT DEFINED CMAKE_MSVC_RUNTIME_LIBRARY)
  set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL" CACHE STRING
    "MSVC runtime library used by Haxeon and HashLink")
endif()

# Write PDBs for Release and MinSizeRel MSVC builds (RelWithDebInfo already
# does) so debuggers and the profiler can name native frames with their
# functions and source lines. /Z7 keeps the debug info in each object, which
# avoids a shared compiler PDB under parallel builds, and the explicit /OPT and
# /INCREMENTAL flags keep the linked code identical to a build without /DEBUG.
if(MSVC)
  add_compile_options($<$<CONFIG:Release,MinSizeRel>:/Z7>)
  add_link_options($<$<CONFIG:Release,MinSizeRel>:/DEBUG> $<$<CONFIG:Release,MinSizeRel>:/OPT:REF>
    $<$<CONFIG:Release,MinSizeRel>:/OPT:ICF> $<$<CONFIG:Release,MinSizeRel>:/INCREMENTAL:NO>)
endif()

# HashLink already carries the platform-specific compiler, linker, and system
# library knowledge. Keep it as a real CMake dependency instead of duplicating
# that knowledge in Haxeon's launch scripts.
set(WITH_VM ON CACHE BOOL "Build the HashLink VM" FORCE)
# A plain variable, so the cache keeps what a person or an enclosing project sets.
set(BUILD_TESTING OFF)
set(WITH_FMT OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_OPENAL OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_SDL OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_SQLITE OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_SSL OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_UI OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_UV OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_VIDEO OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_HEAPS OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
# Nothing builds directx.hdll or dx12.hdll, and FindDirectX's four header checks cost 2.5 s of every Windows configure.
set(WITH_DIRECTX OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
set(WITH_DX12 OFF CACHE BOOL "Do not build optional HashLink libraries" FORCE)
# hl is one self-contained file: libhl (here) and the Haxeon runtime (below) are compiled into it.
set(HL_LIBHL_IN_VM ON CACHE BOOL "Compile libhl into the hl executable" FORCE)

# Each function and variable in a section of its own, so an executable compiled ahead of time drops what it does not use of
# the VM library (cmake/sdk/HaxeonApp.cmake). MSVC's /O2 does it for functions already.
if(NOT MSVC)
  add_compile_options($<$<COMPILE_LANGUAGE:C,CXX>:-ffunction-sections> $<$<COMPILE_LANGUAGE:C,CXX>:-fdata-sections>)
endif()

add_subdirectory(vendor/hashlink hashlink EXCLUDE_FROM_ALL)
# HL_JIT_AARCH64 and HL_NO_JIT_SOURCES, which HashLink's build sets in its own directory only.
include(vendor/hashlink/cmake/hl-sources.cmake)
# The SDK this build makes (docs/design/SDK_LAYOUT.md). The build of the preset whose VM the checkout runs (out/cmake/release,
# out/cmake/windows-msvc on Windows; build.HashLinkPath.forPreset) stages the checkout's own, out/sdk; any other stages one in
# its build directory, so it never replaces it.
if(CMAKE_HOST_WIN32)
  set(_checkout_build "${CMAKE_SOURCE_DIR}/out/cmake/windows-msvc")
else()
  set(_checkout_build "${CMAKE_SOURCE_DIR}/out/cmake/release")
endif()
# The test libraries the driver loads into hl (by name, from the library path) follow it: the checkout's are in out/, where the
# tests look, and any other build's, or a Debug configuration's, stay in its build directory.
if(CMAKE_BINARY_DIR STREQUAL _checkout_build)
  set(HAXEON_SDK_DIR "${CMAKE_SOURCE_DIR}/out/sdk")
  set(HAXEON_RUNTIME_OUTPUT_DIR "$<IF:$<CONFIG:Debug>,${CMAKE_BINARY_DIR}/runtime,${CMAKE_SOURCE_DIR}/out>")
else()
  set(HAXEON_SDK_DIR "${CMAKE_BINARY_DIR}/sdk")
  set(HAXEON_RUNTIME_OUTPUT_DIR "${CMAKE_BINARY_DIR}/runtime")
endif()
# The VM and the programs beside it are the SDK's bin, which the haxeon launcher finds the SDK from (bin/..).
set(HAXEON_HASHLINK_OUTPUT_DIR "${HAXEON_SDK_DIR}/bin")
# The directory earlier layouts published the VM in.
file(REMOVE_RECURSE "${CMAKE_BINARY_DIR}/hashlink-runtime")
# Files earlier layouts built that nothing uses now. A stale libhl shared library beside libhl.a would be what `-lhl`
# links, and a stale haxeon_runtime.hdll reads as if the VM loaded it. haxeon-compiler was the executable built ahead of
# time before it held the CLI (now haxeon-aot), with its C build in out/aot-compiler.
file(GLOB _haxeon_stale_files
  "${HAXEON_HASHLINK_OUTPUT_DIR}/libhl.so*" "${HAXEON_HASHLINK_OUTPUT_DIR}/libhl*.dylib" "${HAXEON_HASHLINK_OUTPUT_DIR}/libhl.dll"
  "${HAXEON_HASHLINK_OUTPUT_DIR}/libhl.a" "${HAXEON_HASHLINK_OUTPUT_DIR}/libhl.lib" "${HAXEON_HASHLINK_OUTPUT_DIR}/libhlprof_hooks.a"
  "${HAXEON_HASHLINK_OUTPUT_DIR}/hlprof_penter.lib"
  "${CMAKE_BINARY_DIR}/runtime/haxeon_runtime.hdll" "${CMAKE_SOURCE_DIR}/out/haxeon_runtime.hdll"
  "${CMAKE_SOURCE_DIR}/out/haxeon-cli.hl" "${CMAKE_SOURCE_DIR}/out/haxeon-cli.hl.inputs"
  "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-compiler" "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-compiler.exe"
  "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-compiler.sources" "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-compiler.pdb")
if(_haxeon_stale_files)
  file(REMOVE ${_haxeon_stale_files})
endif()
file(REMOVE_RECURSE "${CMAKE_SOURCE_DIR}/out/aot-compiler")

# Libraries the VM loads (test HDLLs, native packages) resolve the libhl and patching API from the executable. This is
# the portable CMake equivalent of HashLink's Makefile --export-dynamic flag and also produces the import library that
# Windows libraries link against.
set_target_properties(hl PROPERTIES ENABLE_EXPORTS ON)

target_link_options(hl PRIVATE ${HAXEON_MAIN_STACK_OPTIONS})

# Native builds consume the checked-in lane policy; ValueLaneRuntimeMain verifies it against the SSA generator.

# The Haxeon runtime, compiled once. Its objects are part of hl, which resolves `haxeon_runtime` natives from itself
# (HAXEON_EMBEDDED_RUNTIME), so the VM and the runtime cannot be out of step and no runtime file is loaded.
# Dynamic C FFI (native/ffi, backed by libffi) is gated by HAXEON_ENABLE_FFI and compiled in its own object library so
# core runtime sources never depend on libffi headers or libraries.
option(HAXEON_ENABLE_FFI "Build dynamic C FFI dispatch (native/ffi) with libffi" ON)

include(native/runtime.cmake)
include(cmake/haxeon-blake3.cmake)
add_library(haxeon_runtime_objects OBJECT ${HAXEON_RUNTIME_SOURCES})
set_target_properties(haxeon_runtime_objects PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_include_directories(haxeon_runtime_objects PRIVATE vendor/hashlink/src vendor/blake3)
if(APPLE)
  # process_debug_macos.c includes <mdbg/mdbg.h> on x86-64 macOS, as libhl's std/debug.c does.
  target_include_directories(haxeon_runtime_objects PRIVATE vendor/hashlink/include)
endif()
# Linked into the VM with libhl (HL_LIBHL_IN_VM), so it references libhl's functions directly, not as DLL imports.
target_compile_definitions(haxeon_runtime_objects PRIVATE HL_LIBHL_IN_VM)
# C11, as HashLink compiles its sources (MSVC's <stdatomic.h> requires it); nothing linked here carries libhl's setting.
set_target_properties(haxeon_runtime_objects PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON)
# NativeKit is an optional submodule that bootstrap does not fetch. Only the trace sink in native_trace.c uses it.
if(EXISTS "${CMAKE_SOURCE_DIR}/vendor/nativekit/include/nativekit_trace.h")
  target_include_directories(haxeon_runtime_objects PRIVATE vendor/nativekit/include)
  target_compile_definitions(haxeon_runtime_objects PRIVATE HAXEON_WITH_NATIVEKIT)
endif()
if(CMAKE_C_COMPILER_ID STREQUAL "MSVC")
  # MSVC gates its C11 <stdatomic.h> implementation behind this opt-in.
  target_compile_options(haxeon_runtime_objects PRIVATE /experimental:c11atomics)
endif()

set(_haxeon_ffi_objects)
set(_haxeon_ffi_libs)
if(HAXEON_ENABLE_FFI)
  include(cmake/haxeon-ffi.cmake)
  target_compile_definitions(haxeon_runtime_objects PRIVATE HAXEON_WITH_FFI)
  set(_haxeon_ffi_objects $<TARGET_OBJECTS:haxeon_ffi_objects>)
  set(_haxeon_ffi_libs haxeon_pinned_libffi)
endif()

target_sources(hl PRIVATE $<TARGET_OBJECTS:haxeon_runtime_objects> $<TARGET_OBJECTS:haxeon_blake3_objects> ${_haxeon_ffi_objects})
target_compile_definitions(hl_vm_interface INTERFACE HAXEON_EMBEDDED_RUNTIME)
target_link_libraries(hl PUBLIC ${_haxeon_ffi_libs} ${HAXEON_VM_SYSTEM_LIBRARIES})

# What every library of the VM below has beside HashLink's own objects: libhl's, the runtime's and what the runtime is built on.
set(_haxeon_vm_objects $<TARGET_OBJECTS:hl_vm_objects> $<TARGET_OBJECTS:libhl> $<TARGET_OBJECTS:haxeon_runtime_objects>
  $<TARGET_OBJECTS:haxeon_blake3_objects> ${_haxeon_ffi_objects})

# The VM as a static library: everything in hl but main.c. C programs that host the VM themselves link it, the tests of
# the GC, the profiler and the runtime among them, and each then contains the whole VM. It is named libhl (`-lhl`;
# libhl.lib with MSVC, where hl.lib is the executable's import library).
add_library(hlvm STATIC ${_haxeon_vm_objects} $<TARGET_OBJECTS:hl_jit_objects>)
target_include_directories(hlvm INTERFACE vendor/hashlink/src)
target_compile_features(hlvm INTERFACE c_std_11)
target_link_libraries(hlvm INTERFACE ${_haxeon_ffi_libs} ${HAXEON_VM_SYSTEM_LIBRARIES})
# The SDK takes it into lib/<target> (haxeon-sdk), where C test programs link it.
set_target_properties(hlvm PROPERTIES ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/hashlink-lib")
if(MSVC)
  set_target_properties(hlvm PROPERTIES OUTPUT_NAME libhl)
else()
  set_target_properties(hlvm PROPERTIES OUTPUT_NAME hl)
endif()

# The VM of an app's runner (docs/design/PROJECT_BUILDS.md, the SDK's lib/libhaxeon-app): hlvm with HashLink's entry point
# (hl_vm_main) and the app entry point that starts it on the module beside the executable (native/app/haxeon_app_main.c).
# The runner compiles only a two-line main (native/app/haxeon_app.c), so these are compiled here with hl's own flags.
add_library(haxeon_app_entry OBJECT native/haxeon_vm_main.c native/app/haxeon_app_main.c)
target_link_libraries(haxeon_app_entry PRIVATE hl_vm_interface)
set_target_properties(haxeon_app_entry PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON POSITION_INDEPENDENT_CODE ON)
add_library(haxeon_app STATIC ${_haxeon_vm_objects} $<TARGET_OBJECTS:hl_jit_objects> $<TARGET_OBJECTS:haxeon_app_entry>)
set_target_properties(haxeon_app PROPERTIES OUTPUT_NAME haxeon-app)

# The VM library of executables compiled ahead of time (the SDK's lib/<target>/libhl-aot): hlvm with no JIT. Its objects are hlvm's
# but for the JIT's, whose entry points jit_none.c gives as a VM without the JIT (hl_module_init_aot only), and those that debug
# another process (ptrace, Mach's exception ports, Windows' debug API), which are a library of their own (libhl-debug): a program
# that loads a HashLink library links all of libhl-aot, and only one that calls runtime.ProcessDebug, as haxeon-aot does for
# `haxeon debug-adapter`, or HashLink's own debug natives needs these.
add_library(hlvm_jit_none OBJECT ${HL_NO_JIT_SOURCES})
target_include_directories(hlvm_jit_none PRIVATE vendor/hashlink/src)
# In one library with libhl, whose functions are then not a DLL's imports.
target_compile_definitions(hlvm_jit_none PRIVATE HL_LIBHL_IN_VM)
set_target_properties(hlvm_jit_none PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON POSITION_INDEPENDENT_CODE ON)
# Size, in what an executable compiled ahead of time carries of the VM. The bytecode reader and the loader are not among what
# is made smaller: every start of an executable compiled ahead of time decodes its module image with them, and `haxeon-aot`'s
# is 5 MB, which a warm build waits for. The collector, nearly half of a small program, stays at -O3, without the vectorization
# and alignment padding that its pointer-chasing loops get nothing from; its diagnostics are cold (GC_COLD in gc.c).
if(NOT MSVC)
  set_property(SOURCE vendor/hashlink/src/gc.c TARGET_DIRECTORY libhl
    APPEND PROPERTY COMPILE_OPTIONS -fno-tree-vectorize -fno-tree-slp-vectorize -fno-align-functions -fno-align-loops -fno-align-jumps)
endif()
# Nor the copies of code -O3 makes to split functions, version or peel loops, specialize them for constant arguments, and inline
# what is not declared inline and is not small: 16 KB of every executable, for no throughput on binarytrees and merkletrees.
# -O2 would save 8 KB more, and costs merkletrees 1-3%; -Os, 37 KB more, and concurrent marking 8%.
if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
  set_property(SOURCE vendor/hashlink/src/gc.c TARGET_DIRECTORY libhl
    APPEND PROPERTY COMPILE_OPTIONS -fno-partial-inlining -fno-unswitch-loops -fno-peel-loops -fno-split-loops -fno-split-paths
      -fno-tree-loop-distribution -fno-version-loops-for-strides -fno-inline-functions -fno-ipa-cp-clone)
endif()
set(_process_debug_objects "/(runtime/process_debug(_[a-z0-9]+)?|std/debug|mdbg/[a-zA-Z_]+)[.]c[.]o")
add_library(hlvm_aot STATIC $<FILTER:${_haxeon_vm_objects},EXCLUDE,${_process_debug_objects}>
  $<TARGET_OBJECTS:hlvm_jit_none>)
set_target_properties(hlvm_aot PROPERTIES OUTPUT_NAME hl-aot)
add_library(hlvm_debug STATIC $<FILTER:${_haxeon_vm_objects},INCLUDE,${_process_debug_objects}>)
set_target_properties(hlvm_debug PROPERTIES OUTPUT_NAME hl-debug LINKER_LANGUAGE C)

# What a `--target=hlc` build's C compiles against (docs/design/AOT_BACKEND.md), in lib/<target>, the target it was built for as
# platform.Target spells it (OS-ARCH-ABI, macos-ARCH): the VM library without the JIT (hl-aot), what debugs another process
# (hl-debug) and the pinned libffi (ffi), which the runtime's dispatch of the C calls that are not direct uses; the runtime
# headers and the generated C's fixed part (native/aot/hlc_prelude.h) in include/; and the entry point the generated C links
# with in src/.
haxeon_target_triple(_sdk_target)
set(_sdk_headers
  vendor/hashlink/src/hl.h vendor/hashlink/src/hlc.h vendor/hashlink/src/hlmodule.h vendor/hashlink/src/hlsystem.h
  vendor/hashlink/src/opcodes.h vendor/hashlink/src/gc_inline.h vendor/hashlink/src/gc_write.h vendor/hashlink/src/hl_ffi.h
  native/aot/hlc_prelude.h
  native/shared/float_to_int.h
  native/shared/hx_bytes_header.h)
list(TRANSFORM _sdk_headers PREPEND "${CMAKE_SOURCE_DIR}/")

# The SDK (docs/design/SDK_LAYOUT.md): what an app's runner and an ahead-of-time build consume, in the layout a release ships.
# A checkout stages it in HAXEON_SDK_DIR (out/sdk); its manifest names the checkout's own stdlib and templates, and the checkout
# as the source root. Libraries go under lib/<target>, the target this build makes them for. The manifest is written when
# CMake configures, as the launcher reads it before anything is built.
file(STRINGS "${CMAKE_SOURCE_DIR}/src/project/PackageCompatibility.hx" _haxeon_version_line
  REGEX "CURRENT_HAXEON = \"[0-9]+\\.[0-9]+\\.[0-9]+\"")
string(REGEX MATCH "[0-9]+\\.[0-9]+\\.[0-9]+" HAXEON_VERSION "${_haxeon_version_line}")
if(NOT HAXEON_VERSION)
  message(FATAL_ERROR "No CURRENT_HAXEON in src/project/PackageCompatibility.hx")
endif()
set(_sdk_generated "${CMAKE_BINARY_DIR}/sdk-generated")
include(CMakePackageConfigHelpers)
write_basic_package_version_file("${_sdk_generated}/HaxeonConfigVersion.cmake" VERSION "${HAXEON_VERSION}"
  COMPATIBILITY SameMinorVersion ARCH_INDEPENDENT)
file(CONFIGURE OUTPUT "${HAXEON_SDK_DIR}/haxeon-sdk.toml" CONTENT "# Haxeon's SDK manifest (docs/design/SDK_LAYOUT.md).
version = \"${HAXEON_VERSION}\"
# The checkout this SDK was built from: its tools, sources and tests.
source = \"${CMAKE_SOURCE_DIR}\"

[roots]
stdlib = \"${CMAKE_SOURCE_DIR}/stdlib\"
templates = \"${CMAKE_SOURCE_DIR}/templates\"
registry = \"${HAXEON_SDK_DIR}/registry\"
")
# The SDK's haxeon registry (docs/design/SDK_LAYOUT.md). A checkout's is this index: each package in packages/ at Haxeon's version,
# resolved live from its directory (`path`), so an edit to a package shows on the next build; a release publishes the same
# packages into its own (`haxeon dev package`). A package whose manifest says `publish = false` is in neither.
haxeon_glob(_registry_manifests "${CMAKE_SOURCE_DIR}/packages/*/haxeon.toml")
set(_registry_index "{\"version\": 1, \"packages\": {}}")
foreach(_registry_manifest IN LISTS _registry_manifests)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_registry_manifest}")
  file(READ "${_registry_manifest}" _registry_text)
  # CMake's ^ and $ are the ends of the whole text, not of a line, so a line's end is spelled out.
  string(REGEX MATCH "(^|\n)[ \t]*publish[ \t]*=[ \t]*false([ \t\r\n#]|$)" _registry_no_publish "${_registry_text}")
  if(_registry_no_publish)
    continue()
  endif()
  get_filename_component(_registry_root "${_registry_manifest}" DIRECTORY)
  get_filename_component(_registry_name "${_registry_root}" NAME)
  string(JSON _registry_index SET "${_registry_index}" packages "${_registry_name}"
    "{\"versions\": [{\"version\": \"${HAXEON_VERSION}\", \"path\": \"${_registry_root}\"}]}")
endforeach()
file(CONFIGURE OUTPUT "${HAXEON_SDK_DIR}/registry/index.json" CONTENT "${_registry_index}\n")
set(_sdk_lib "${HAXEON_SDK_DIR}/lib/${_sdk_target}")
# The SDK's cmake/: its CMake package, the scripts native packages' CMake builds include or run
# (build.native.NativeCMakeProvider, NativeCache), the toolchain installers, and the project of the static libraries a
# console program's release build links (static-link/). The launcher's haxeon-command brings an edit to them along.
set(_sdk_cmake_files)
set(_cmake_sources HaxeonConfig.cmake HaxeonTarget.cmake HaxeonApp.cmake HaxeonWebHost.cmake haxeon_web_host.c)
list(TRANSFORM _cmake_sources PREPEND "${CMAKE_SOURCE_DIR}/cmake/sdk/")
foreach(_script IN ITEMS native frame-pointers instrument locked publish real-path android-toolchain zig-toolchain)
  list(APPEND _cmake_sources "${CMAKE_SOURCE_DIR}/cmake/haxeon-${_script}.cmake")
endforeach()
haxeon_stage(_sdk_cmake_files "${HAXEON_SDK_DIR}/cmake" ${_cmake_sources} "${_sdk_generated}/HaxeonConfigVersion.cmake")
haxeon_stage(_sdk_cmake_files "${HAXEON_SDK_DIR}/cmake/static-link" "${CMAKE_SOURCE_DIR}/cmake/static-link/CMakeLists.txt")
if(EXISTS "${CMAKE_SOURCE_DIR}/vendor/nativekit/modules/gpu/tools/CMakeLists.txt" AND NOT CMAKE_CROSSCOMPILING)
  add_subdirectory(vendor/nativekit/modules/gpu/tools shader-tools)
  set(_shader_tool "${HAXEON_HASHLINK_OUTPUT_DIR}/nkgpu-shaders${CMAKE_EXECUTABLE_SUFFIX}")
  add_custom_command(OUTPUT "${_shader_tool}"
    COMMAND "${CMAKE_COMMAND}" "-DFROM=$<TARGET_FILE:nkgpu-shaders>" "-DTO=${_shader_tool}"
      -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    DEPENDS nkgpu-shaders "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    VERBATIM)
endif()

# The stack traces of release executables compiled ahead of time (the SDK's lib/<target>/libhaxeon-stack), the same for every
# program, so no program's build compiles them: with the flags of its C, and for size, as they run when a stack is named.
add_library(hlc_stack STATIC
  native/aot/hlc_stack.c
  native/aot/hlc_stack_symbols.c
  native/aot/hlc_stack_dwarf.c
  native/aot/hlc_stack_unwind.c)
target_include_directories(hlc_stack PRIVATE vendor/hashlink/src native/aot native/shared)
target_compile_options(hlc_stack PRIVATE ${HAXEON_C_MODULE_OPTIONS} $<IF:$<BOOL:${MSVC}>,$<$<NOT:$<CONFIG:Debug>>:/O2>,-Os>)
if(WIN32)
  target_compile_definitions(hlc_stack PRIVATE HL_IMPORT=extern)
endif()
set_target_properties(hlc_stack PROPERTIES OUTPUT_NAME haxeon-stack C_STANDARD 11 C_EXTENSIONS ON POSITION_INDEPENDENT_CODE ON)

# The entry point and module startup of release executables compiled ahead of time without static native libraries or custom
# compile defines (the SDK's lib/<target>/libhaxeon-aot-main), the same for every such program, so no program's build compiles
# them.
add_library(hlc_main STATIC native/app/haxeon_app.c native/aot/hlc_main.c)
target_include_directories(hlc_main PRIVATE vendor/hashlink/src native/aot native/shared)
target_compile_options(hlc_main PRIVATE ${HAXEON_C_MODULE_OPTIONS} $<IF:$<BOOL:${MSVC}>,$<$<NOT:$<CONFIG:Debug>>:/O2>,-O2>)
if(WIN32)
  target_compile_definitions(hlc_main PRIVATE HL_IMPORT=extern)
endif()
set_target_properties(hlc_main PROPERTIES OUTPUT_NAME haxeon-aot-main C_STANDARD 11 C_EXTENSIONS ON POSITION_INDEPENDENT_CODE ON)

set(_sdk_files)
haxeon_stage_library(_sdk_files "${_sdk_lib}" hlc_stack haxeon-stack)
haxeon_stage_library(_sdk_files "${_sdk_lib}" hlc_main haxeon-aot-main)
haxeon_stage_library(_sdk_files "${_sdk_lib}" hlvm hl)
haxeon_stage_library(_sdk_files "${_sdk_lib}" hlvm_aot hl-aot)
haxeon_stage_library(_sdk_files "${_sdk_lib}" hlvm_debug hl-debug)
haxeon_stage_library(_sdk_files "${_sdk_lib}" haxeon_app haxeon-app)
if(HAXEON_ENABLE_FFI)
  haxeon_stage_library(_sdk_files "${_sdk_lib}" haxeon_pinned_libffi ffi)
endif()
haxeon_stage(_sdk_files "${HAXEON_SDK_DIR}/include" ${_sdk_headers})
haxeon_stage(_sdk_files "${HAXEON_SDK_DIR}/src" "${CMAKE_SOURCE_DIR}/native/app/haxeon_app.c"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_main.c"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack_internal.h"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack.c"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack_symbols.c"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack_dwarf.c"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack_unwind.c"
  "${CMAKE_SOURCE_DIR}/native/aot/hlc_inflate.h" "${CMAKE_SOURCE_DIR}/native/aot/hlc_cxx_terminate.cpp")
# The debugger scripts that print Haxe values in programs compiled ahead of time (tools/debug/README.md).
haxeon_stage(_sdk_files "${HAXEON_SDK_DIR}/share/debug" "${CMAKE_SOURCE_DIR}/tools/debug/haxeon_values.py"
  "${CMAKE_SOURCE_DIR}/tools/debug/haxeon_inline.py"
  "${CMAKE_SOURCE_DIR}/tools/debug/haxeon_gdb.py" "${CMAKE_SOURCE_DIR}/tools/debug/haxeon_lldb.py"
  "${CMAKE_SOURCE_DIR}/tools/debug/haxeon.natvis" "${CMAKE_SOURCE_DIR}/tools/debug/README.md")
add_custom_target(haxeon-sdk ALL DEPENDS ${_sdk_files} ${_sdk_cmake_files})

if(TARGET nkgpu-shaders)
  add_custom_target(haxeon-shader-tool DEPENDS "${_shader_tool}")
  add_dependencies(haxeon-sdk haxeon-shader-tool)
endif()

include(cmake/haxeon-platforms.cmake)

add_subdirectory(tests/native)

# The wasm32 runtimes committed in stdlib/runtime/wasm: haxeon-wasm-runtime and haxeon-wasm-runtime-check.
include(cmake/haxeon-wasm-runtime.cmake)

# The haxeon command: the VM with an entry point that runs the Haxeon CLI's bytecode (native/haxeon_main.c), which is
# compiled here from the CLI's sources by the checked-in compiler (bootstrap/compiler.hl) on the hl built here, as
# cli.dev.ToolArtifacts builds the other tools.
set(HAXEON_BOOTSTRAP_COMPILER "${CMAKE_SOURCE_DIR}/bootstrap/compiler.hl")
set(HAXEON_PROGRAM_STAGING_DIR "${CMAKE_BINARY_DIR}/hashlink-staging")
set(HAXEON_PROGRAMS hl hlprof-live)
set(HAXEON_CLI_BYTECODE "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-cli.hl")
add_executable(haxeon native/haxeon_main.c native/haxeon_vm_main.c)
haxeon_link_whole_archive(haxeon hlvm)
# HashLink's main.c is compiled as hl compiles it.
target_link_libraries(haxeon PRIVATE hl_vm_interface)
set_target_properties(haxeon PROPERTIES ENABLE_EXPORTS ON C_STANDARD 11 C_STANDARD_REQUIRED ON)
target_link_options(haxeon PRIVATE ${HAXEON_MAIN_STACK_OPTIONS})
# On Apple Silicon a JIT needs the allow-jit entitlement, as the HashLink build signs hl.
if(APPLE AND HL_JIT_AARCH64)
  add_custom_command(TARGET haxeon POST_BUILD
    COMMAND codesign --force --sign - --entitlements
      "${CMAKE_SOURCE_DIR}/vendor/hashlink/other/osx/hl_jit.entitlements" "$<TARGET_FILE:haxeon>"
    COMMENT "Signing haxeon with allow-jit entitlement"
  )
endif()
list(APPEND HAXEON_PROGRAMS haxeon)

# The CLI's bytecode, a release build (ToolArtifacts.BUILD_MODE) rebuilt when a source of the compiler's class paths, the
# standard library, the checked-in compiler or the VM changes. The compiler writes files of its own beside the output;
# only the bytecode is published.
# The files of the class paths are listed once, relative to the checkout, and each list below is a part of it.
haxeon_glob(_haxeon_tree RECURSE RELATIVE "${CMAKE_SOURCE_DIR}"
  "${CMAKE_SOURCE_DIR}/src/*" "${CMAKE_SOURCE_DIR}/lib/*" "${CMAKE_SOURCE_DIR}/stdlib/*")
set(_haxeon_tree_modules ${_haxeon_tree})
list(FILTER _haxeon_tree_modules INCLUDE REGEX "\\.hx$")
list(TRANSFORM _haxeon_tree_modules PREPEND "${CMAKE_SOURCE_DIR}/" OUTPUT_VARIABLE _haxeon_cli_sources)
# The packages the CLI formats HXON with (build.CompilerSources.PACKAGES), and every file of them: a schema is embedded.
include("${CMAKE_SOURCE_DIR}/cmake/haxeon-compiler-server.cmake")
set(_haxeon_package_arguments)
set(_haxeon_package_sources)
foreach(_package IN LISTS HAXEON_COMPILER_PACKAGES)
  string(REGEX MATCH "^([^=]*)=(.*)$" _ "${_package}")
  set(_package_name "${CMAKE_MATCH_1}")
  set(_package_source "${CMAKE_SOURCE_DIR}/${CMAKE_MATCH_2}")
  list(APPEND _haxeon_package_arguments "--package-root=${_package_name}=${_package_source}"
    "--escaping-closures=${_package_source}")
  haxeon_glob(_package_files RECURSE "${_package_source}/*")
  list(APPEND _haxeon_package_sources ${_package_files})
endforeach()
set(_haxeon_cli_staged "${HAXEON_PROGRAM_STAGING_DIR}/haxeon-cli/haxeon-cli.hl")
# What compiles the CLI, to bytecode here and to C for haxeon-cli-aot below.
set(_haxeon_cli_compile "$<TARGET_FILE:hl>" --gc-full-only "${HAXEON_BOOTSTRAP_COMPILER}" --build-mode=release
  --verbosity=quiet --entry=cli.Cli "--stdlib=${CMAKE_SOURCE_DIR}/stdlib"
  "--root=${CMAKE_SOURCE_DIR}/src"
  ${_haxeon_package_arguments}
  "${CMAKE_SOURCE_DIR}/src/cli/Cli.hx")
set(_haxeon_cli_inputs ${_haxeon_cli_sources} ${_haxeon_package_sources} "${HAXEON_BOOTSTRAP_COMPILER}" hl)
add_custom_command(OUTPUT "${_haxeon_cli_staged}"
  COMMAND ${_haxeon_cli_compile} "--output=${_haxeon_cli_staged}"
  DEPENDS ${_haxeon_cli_inputs}
  WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
  COMMENT "Compiling the Haxeon CLI"
  VERBATIM
)
add_custom_command(OUTPUT "${HAXEON_CLI_BYTECODE}"
  COMMAND "${CMAKE_COMMAND}" "-DFROM=${_haxeon_cli_staged}" "-DTO=${HAXEON_CLI_BYTECODE}"
    -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
  DEPENDS "${_haxeon_cli_staged}" "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
  COMMENT "Publishing the Haxeon CLI"
  VERBATIM
)

# The CLI alone built ahead of time, bin/haxeon-cli-aot: it starts several times faster than the VM compiles the bytecode, and
# in a third of the time of haxeon-aot, which holds the compiler too (build.AotCompiler). native/haxeon_main.c runs it while it is
# no older than the bytecode. haxeon-native builds it; haxeon-command, which every launch brings up to date, does not, so an
# edit waits for no C compiler. It is compiled to C, which the CLI's bytecode then builds (`haxeon dev aot --c-sources`,
# cli.dev.AotProgram), as `haxeon dev aot` builds haxeon-aot.
if(NOT CMAKE_CROSSCOMPILING)
  set(_haxeon_cli_aot_default ON)
else()
  set(_haxeon_cli_aot_default OFF)
endif()
option(HAXEON_CLI_AOT "Build the CLI ahead of time (haxeon-cli-aot)" ${_haxeon_cli_aot_default})
if(HAXEON_CLI_AOT)
  set(_cli_aot_dir "${CMAKE_BINARY_DIR}/cli-aot")
  set(HAXEON_CLI_AOT_EXECUTABLE "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-cli-aot${CMAKE_EXECUTABLE_SUFFIX}")
  set(_cli_aot_built "${_cli_aot_dir}/haxeon-cli-aot${CMAKE_EXECUTABLE_SUFFIX}")
  set(_cli_aot_environment "HAXEON_SDK=${HAXEON_SDK_DIR}")
  if(CMAKE_GENERATOR MATCHES "Ninja")
    list(APPEND _cli_aot_environment "HAXEON_NINJA=${CMAKE_MAKE_PROGRAM}")
  endif()
  set(_cli_aot_link dev aot "--c-sources=${_cli_aot_dir}/haxeon-cli-aot.c" "--output=${_cli_aot_dir}/haxeon-cli-aot"
    "--build-dir=${_cli_aot_dir}/build" "--target=${_sdk_target}" "--toolchain=${CMAKE_C_COMPILER}")
  # For size: -Os takes a third off haxeon-cli-aot and leaves startup and stack traces as -O2 has them; lint, the CLI's
  # most CPU-bound command, takes about 15% more. MSVC keeps /O2.
  if(NOT MSVC)
    list(APPEND _cli_aot_link --c-flag=-Os)
  endif()
  # MSVC's stack traces read the PDB beside the executable. Match the outer build's CRT (Debug preset uses /MDd).
  set(_cli_aot_publish_pdb)
  if(MSVC)
    list(APPEND _cli_aot_link "--c-flag=$<IF:$<CONFIG:Debug>,/MDd,/MD>")
    set(_cli_aot_publish_pdb COMMAND "${CMAKE_COMMAND}" "-DFROM=${_cli_aot_dir}/haxeon-cli-aot.pdb"
      "-DTO=${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-cli-aot.pdb" -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake")
  endif()
  # On macOS they read the dSYM beside the executable, a directory, which the link's dsymutil wrote beside the built one.
  set(_cli_aot_publish_dsym)
  if(APPLE)
    set(_cli_aot_publish_dsym
      COMMAND "${CMAKE_COMMAND}" -E rm -rf "${HAXEON_CLI_AOT_EXECUTABLE}.dSYM"
      COMMAND "${CMAKE_COMMAND}" -E copy_directory "${_cli_aot_built}.dSYM" "${HAXEON_CLI_AOT_EXECUTABLE}.dSYM")
  endif()
  foreach(_architecture IN LISTS CMAKE_OSX_ARCHITECTURES)
    list(APPEND _cli_aot_link --c-flag=-arch "--c-flag=${_architecture}" --link-flag=-arch "--link-flag=${_architecture}")
  endforeach()
  # The bytecode runs the link, and is published first: the launcher compares their times.
  add_custom_command(OUTPUT "${HAXEON_CLI_AOT_EXECUTABLE}"
    COMMAND ${_haxeon_cli_compile} --target=hlc "--output=${_cli_aot_dir}/haxeon-cli-aot"
    COMMAND "${CMAKE_COMMAND}" -E env ${_cli_aot_environment} "$<TARGET_FILE:hl>" "${HAXEON_CLI_BYTECODE}" ${_cli_aot_link}
    ${_cli_aot_publish_pdb}
    ${_cli_aot_publish_dsym}
    COMMAND "${CMAKE_COMMAND}" "-DFROM=${_cli_aot_built}" "-DTO=${HAXEON_CLI_AOT_EXECUTABLE}"
      -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    COMMAND "${CMAKE_COMMAND}" -E touch "${HAXEON_CLI_AOT_EXECUTABLE}"
    DEPENDS ${_haxeon_cli_inputs} "${HAXEON_CLI_BYTECODE}" ${_sdk_files} ${_sdk_cmake_files}
      "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building the Haxeon CLI ahead of time"
    USES_TERMINAL
    VERBATIM
  )
  add_custom_target(haxeon-cli-aot DEPENDS "${HAXEON_CLI_AOT_EXECUTABLE}")
endif()

# The compiler worker's bytecode, which a build otherwise compiles into the compile server's session directory before its
# first compile (build.execution.CompilerClient; 17 to 29 s on Windows): compiled here while the CLI is, with the arguments
# the CLI uses (HAXEON_WORKER_ARGUMENTS, build.CompilerSources.selfHostedFlags), and published beside the VM with the stamp
# the CLI checks before copying it instead (build.CompilerSources.prebuiltWorker). haxeon-native builds it; haxeon-command,
# which every launch brings up to date, does not. The stamp covers every file of the roots, so they are all inputs. Four
# steps (cmake/haxeon-compiler-server.cmake): a snapshot of the files' sizes and times, then the compile and the stamp side
# by side, then the publication, which checks the snapshot again. The VM only runs the compiler, so it is ordered before
# the steps (by the target reference in COMMAND) without being an input of theirs. On by default on Windows, where a
# session's first worker compile is the slowest.
if(WIN32)
  set(_haxeon_prebuilt_worker_default ON)
else()
  set(_haxeon_prebuilt_worker_default OFF)
endif()
option(HAXEON_PREBUILT_WORKER "Compile the compiler worker's bytecode in the native build" ${_haxeon_prebuilt_worker_default})
if(HAXEON_PREBUILT_WORKER)
  # The sources the self-hosted compiler reads, listed as build.CompilerSources.selfHostedArguments lists them: relative
  # to the checkout, in byte order.
  set(_haxeon_worker_source_list ${_haxeon_tree_modules})
  list(FILTER _haxeon_worker_source_list INCLUDE REGEX "^(src|stdlib)/")
  list(SORT _haxeon_worker_source_list)
  list(JOIN _haxeon_worker_source_list "\n" _haxeon_worker_source_text)
  set(_haxeon_worker_sources_file "${CMAKE_BINARY_DIR}/haxeon-worker-sources.txt")
  file(CONFIGURE OUTPUT "${_haxeon_worker_sources_file}" CONTENT "${_haxeon_worker_source_text}\n")
  set(_haxeon_worker_inputs ${_haxeon_tree})
  list(FILTER _haxeon_worker_inputs INCLUDE REGEX "^(src|stdlib)/")
  list(TRANSFORM _haxeon_worker_inputs PREPEND "${CMAKE_SOURCE_DIR}/")
  list(APPEND _haxeon_worker_inputs ${_haxeon_package_sources})
  set(HAXEON_PREBUILT_WORKER_FILE "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-compiler-server.hl")
  set(_worker_dir "${CMAKE_BINARY_DIR}/compiler-server")
  set(_worker_script "${CMAKE_SOURCE_DIR}/cmake/haxeon-compiler-server.cmake")
  set(_worker_script_arguments "-DCHECKOUT=${CMAKE_SOURCE_DIR}" "-DCOMPILER=${HAXEON_BOOTSTRAP_COMPILER}"
    "-DSNAPSHOT=${_worker_dir}/snapshot.txt" "-DEXTRA=${_haxeon_worker_sources_file}" "-DSTAMP=${_worker_dir}/stamp.txt")
  set(_worker_inputs ${_haxeon_worker_inputs} "${_haxeon_worker_sources_file}" "${HAXEON_BOOTSTRAP_COMPILER}"
    "${_worker_script}")
  set(_worker_warmed)
  if(WIN32)
    # Eight steps read the sources in parts, side by side, before the snapshot: on a fresh Windows checkout the virus scanner
    # checks each file on its first read, which costs the stamp and each compile seconds when they read them one at a time.
    list(LENGTH _haxeon_worker_inputs _worker_input_count)
    foreach(_part RANGE 7)
      set(_part_files)
      set(_index ${_part})
      while(_index LESS _worker_input_count)
        list(GET _haxeon_worker_inputs ${_index} _file)
        list(APPEND _part_files "${_file}")
        math(EXPR _index "${_index} + 8")
      endwhile()
      list(JOIN _part_files "\n" _part_text)
      file(CONFIGURE OUTPUT "${_worker_dir}/warm-${_part}.txt" CONTENT "${_part_text}\n" @ONLY)
      add_custom_command(OUTPUT "${_worker_dir}/warm-${_part}.done"
        COMMAND "${CMAKE_COMMAND}" -DMODE=warm "-DLIST=${_worker_dir}/warm-${_part}.txt"
          "-DDONE=${_worker_dir}/warm-${_part}.done" -P "${_worker_script}"
        DEPENDS ${_part_files} "${_worker_dir}/warm-${_part}.txt" "${_worker_script}"
        COMMENT "Reading the compiler worker's sources (${_part})"
        VERBATIM
      )
      list(APPEND _worker_warmed "${_worker_dir}/warm-${_part}.done")
    endforeach()
  endif()
  add_custom_command(OUTPUT "${_worker_dir}/snapshot.txt"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${_worker_dir}"
    COMMAND "${CMAKE_COMMAND}" -DMODE=snapshot ${_worker_script_arguments} -P "${_worker_script}"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    DEPENDS ${_worker_inputs} ${_worker_warmed}
    COMMENT "Recording the compiler worker's sources"
    VERBATIM
  )
  add_custom_command(OUTPUT "${_worker_dir}/program.hl"
    COMMAND "$<TARGET_FILE:hl>" --gc-full-only "${HAXEON_BOOTSTRAP_COMPILER}" ${HAXEON_WORKER_ARGUMENTS}
      "--sources-file=${_haxeon_worker_sources_file}" "--output=${_worker_dir}/program.hl"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    DEPENDS "${_worker_dir}/snapshot.txt" ${_worker_inputs}
    COMMENT "Compiling the compiler worker with the self-hosted compiler"
    VERBATIM
  )
  add_custom_command(OUTPUT "${_worker_dir}/stamp.txt"
    COMMAND "${CMAKE_COMMAND}" -DMODE=stamp ${_worker_script_arguments} -P "${_worker_script}"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    DEPENDS "${_worker_dir}/snapshot.txt" ${_worker_inputs}
    COMMENT "Stamping the compiler worker"
    VERBATIM
  )
  add_custom_command(OUTPUT "${HAXEON_PREBUILT_WORKER_FILE}" "${HAXEON_PREBUILT_WORKER_FILE}.sources"
    COMMAND "${CMAKE_COMMAND}" -DMODE=publish ${_worker_script_arguments} "-DFROM=${_worker_dir}/program.hl"
      "-DTO=${HAXEON_PREBUILT_WORKER_FILE}" -P "${_worker_script}"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    DEPENDS "${_worker_dir}/program.hl" "${_worker_dir}/stamp.txt" "${_worker_dir}/snapshot.txt" "${_worker_script}"
      "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    COMMENT "Publishing the compiler worker"
    VERBATIM
  )
  add_custom_target(haxeon-compiler-server DEPENDS "${HAXEON_PREBUILT_WORKER_FILE}")
  # The snapshot and the stamp need no VM, so their own target lets them run from the start of the native build, while
  # the C compiles do; reading the sources first also spares the two compiles that read them later the virus scanner's
  # first-read checks. A command two targets share is ordered after what both of them depend on, so not after hl.
  add_custom_target(haxeon-compiler-server-sources DEPENDS "${_worker_dir}/snapshot.txt" "${_worker_dir}/stamp.txt")
endif()

# The programs link in a staging directory and are published to the HashLink directory by rename, never overwritten
# in place: a running VM (the CLI, the test driver, a compiler worker) keeps the file it started from while the native
# build replaces it. The import library Windows libraries link against stays in the HashLink directory.
set(HAXEON_PUBLISHED_PROGRAMS)
foreach(_program IN LISTS HAXEON_PROGRAMS)
  set_target_properties(${_program} PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${HAXEON_PROGRAM_STAGING_DIR}"
    ARCHIVE_OUTPUT_DIRECTORY "${HAXEON_HASHLINK_OUTPUT_DIR}"
  )
  set(_published "${HAXEON_HASHLINK_OUTPUT_DIR}/${_program}${CMAKE_EXECUTABLE_SUFFIX}")
  add_custom_command(OUTPUT "${_published}"
    COMMAND "${CMAKE_COMMAND}" "-DFROM=$<TARGET_FILE:${_program}>" "-DTO=${_published}"
      -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    DEPENDS ${_program} "$<TARGET_FILE:${_program}>" "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    COMMENT "Publishing ${_program}"
    VERBATIM
  )
  list(APPEND HAXEON_PUBLISHED_PROGRAMS "${_published}")
endforeach()
# The VM without the programs it runs: refreshing the checked-in compiler builds only this, as the CLI is built by that
# compiler, which may be the one too old for the sources.
add_custom_target(haxeon-vm DEPENDS ${HAXEON_PUBLISHED_PROGRAMS})

# Instrumented native builds link the function hooks from the SDK's lib/<target>: hlprof_penter.lib for /Gh /GH on Windows,
# libhlprof_hooks.a for the compiler's -finstrument-functions on Linux.
foreach(_hooks IN ITEMS hlprof_penter hlprof_hooks)
  if(TARGET ${_hooks})
    set_target_properties(${_hooks} PROPERTIES ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/hashlink-lib")
    # The hooks are HashLink's targets, defined in its directory: a target of this one copies them.
    set(_hooks_library)
    haxeon_stage_library(_hooks_library "${_sdk_lib}" ${_hooks} ${_hooks})
    add_custom_target(${_hooks}-sdk ALL DEPENDS ${_hooks_library})
  endif()
endforeach()

add_custom_target(haxeon-native DEPENDS ${HAXEON_PUBLISHED_PROGRAMS} ${HAXEON_CLI_BYTECODE} hldump hlvm jit_native_properties
  runtime_array_interop gc_library_marked gc_library_plain
  haxeon-sdk
  haxeon-native-tests)
# What the haxeon launchers bring up to date before running it: the command, the CLI's bytecode, and the VM beside it, which
# the CLI runs compiled tools on (`haxeon doc`, `haxeon lint --workspace`).
add_custom_target(haxeon-command DEPENDS "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon${CMAKE_EXECUTABLE_SUFFIX}"
  "${HAXEON_HASHLINK_OUTPUT_DIR}/hl${CMAKE_EXECUTABLE_SUFFIX}" "${HAXEON_CLI_BYTECODE}"
  ${_sdk_cmake_files} ${_shader_tool})
# Optional SDK stdlib base build cache (<sdk>/build-cache): explicit target, not part of haxeon-native or ALL so
# everyday native builds stay fast. Run `cmake --build --preset <preset> --target haxeon-stdlib-cache` or
# `scripts/build-stdlib-cache.sh [--all-targets]`.
add_custom_target(haxeon-stdlib-cache
  COMMAND "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon${CMAKE_EXECUTABLE_SUFFIX}" dev build-stdlib-cache
  DEPENDS haxeon-command
  WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
  COMMENT "Building stdlib base build cache in ${HAXEON_SDK_DIR}/build-cache"
  VERBATIM
)
if(TARGET haxeon-cli-aot)
  add_dependencies(haxeon-native haxeon-cli-aot)
endif()
if(TARGET haxeon-compiler-server)
  add_dependencies(haxeon-native haxeon-compiler-server haxeon-compiler-server-sources)
endif()
foreach(_hooks IN ITEMS hlprof_penter hlprof_hooks)
  if(TARGET ${_hooks})
    add_dependencies(haxeon-native ${_hooks}-sdk)
  endif()
endforeach()
