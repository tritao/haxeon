cmake_minimum_required(VERSION 3.24)

project(haxeon_native LANGUAGES C CXX)

# The sampling profiler walks native stacks along frame pointers; the runtime and the other native targets keep them,
# as the native packages Haxeon builds do.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/haxeon-frame-pointers.cmake")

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
set(BUILD_TESTING OFF CACHE BOOL "Do not build vendored HashLink tests" FORCE)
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

option(HAXEON_GC_APPLE_SOFTWARE_TEST "Build unvalidated Apple AArch64 software GC test backend" OFF)
if(HAXEON_GC_APPLE_SOFTWARE_TEST)
  if(NOT APPLE OR NOT CMAKE_OSX_ARCHITECTURES MATCHES "arm64" OR CMAKE_OSX_ARCHITECTURES MATCHES "x86_64")
    message(FATAL_ERROR "Apple software GC tests require an Apple AArch64 target")
  endif()
endif()

add_subdirectory(vendor/hashlink hashlink EXCLUDE_FROM_ALL)
if(HAXEON_GC_APPLE_SOFTWARE_TEST)
  target_compile_definitions(libhl PRIVATE HL_GC_APPLE_SOFTWARE_TEST=1)
endif()
# The SDK this build makes (docs/design/SDK_LAYOUT.md). The build of the preset whose VM the checkout runs (out/cmake/release,
# out/cmake/windows-msvc on Windows; build.HashLinkPath.forPreset) stages the checkout's own, out/sdk; any other stages one in
# its build directory, so it never replaces it.
if(CMAKE_HOST_WIN32)
  set(_checkout_build "${CMAKE_SOURCE_DIR}/out/cmake/windows-msvc")
else()
  set(_checkout_build "${CMAKE_SOURCE_DIR}/out/cmake/release")
endif()
if(CMAKE_BINARY_DIR STREQUAL _checkout_build)
  set(HAXEON_SDK_DIR "${CMAKE_SOURCE_DIR}/out/sdk")
else()
  set(HAXEON_SDK_DIR "${CMAKE_BINARY_DIR}/sdk")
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

# Test libraries the driver loads into hl (by name, from the library path).
if(CMAKE_BUILD_TYPE STREQUAL "Debug")
  set(HAXEON_RUNTIME_OUTPUT_DIR "${CMAKE_BINARY_DIR}/runtime")
else()
  set(HAXEON_RUNTIME_OUTPUT_DIR "${CMAKE_SOURCE_DIR}/out")
endif()

# Libraries the VM loads (test HDLLs, native packages) resolve the libhl and patching API from the executable. This is
# the portable CMake equivalent of HashLink's Makefile --export-dynamic flag and also produces the import library that
# Windows libraries link against.
set_target_properties(hl PROPERTIES ENABLE_EXPORTS ON)

# The main thread of a program that runs Haxe code gets the 8 MB stack Linux and macOS give it. Windows reserves only
# what the executable's header asks for, 1 MB by default, and the compiler's recursion (typing an initializer forces the
# fields it reads, each in a nested typing) overflows that on inputs the other platforms compile.
function(haxeon_use_unix_main_stack target)
  if(MSVC)
    target_link_options(${target} PRIVATE /STACK:8388608)
  elseif(WIN32)
    target_link_options(${target} PRIVATE -Wl,--stack,8388608)
  endif()
endfunction()
haxeon_use_unix_main_stack(hl)

# Native builds consume the checked-in lane policy; ValueLaneRuntimeMain verifies it against the SSA generator.

# The Haxeon runtime, compiled once. Its objects are part of hl, which resolves `haxeon_runtime` natives from itself
# (HAXEON_EMBEDDED_RUNTIME), so the VM and the runtime cannot be out of step and no runtime file is loaded.
include(native/runtime.cmake)
add_library(haxeon_runtime_objects OBJECT ${HAXEON_RUNTIME_SOURCES})
set_target_properties(haxeon_runtime_objects PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_include_directories(haxeon_runtime_objects PRIVATE vendor/hashlink/src)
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
set(HAXEON_STATIC_LIBFFI_ROOT "${CMAKE_SOURCE_DIR}/.tools/libffi-static")
get_property(_multi_config GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(MSVC AND NOT _multi_config AND NOT CMAKE_BUILD_TYPE STREQUAL "Debug")
  # The default Windows preset compiles libffi itself, with its own flags and CRT, alongside the VM.
  include(cmake/libffi-msvc.cmake)
  add_library(haxeon_pinned_libffi ALIAS haxeon_libffi)
elseif(WIN32)
  # A Debug configuration links a libffi built in a tree of its own, as CMake's Debug flags carry /RTC1 and libffi's
  # hand-built call frames must not get it; the runtime has /MD and /MDd configurations, so the archive must use the
  # matching MSVC CRT for each. Each is built here the first time a configure needs it.
  if(_multi_config)
    set(_libffi_configs Release Debug)
  else()
    set(_libffi_configs Debug)
  endif()
  include(cmake/libffi.cmake)
  add_library(haxeon_pinned_libffi STATIC IMPORTED GLOBAL)
  foreach(_config IN LISTS _libffi_configs)
    string(TOUPPER "${_config}" _config_upper)
    string(TOLOWER "${_config}" _config_lower)
    set(_libffi_root "${HAXEON_STATIC_LIBFFI_ROOT}/msvc-${_config_lower}")
    build_pinned_libffi_msvc("${CMAKE_SOURCE_DIR}" "${HAXEON_STATIC_LIBFFI_ROOT}" ${_config} FALSE)
    find_path(HAXEON_VENDORED_LIBFFI_INCLUDE_DIR NAMES ffi.h
      PATHS "${_libffi_root}/include"
      NO_DEFAULT_PATH
      REQUIRED
    )
    find_library(HAXEON_VENDORED_LIBFFI_${_config_upper}_LIBRARY NAMES ffi libffi ffi-8 libffi-8
      PATHS "${_libffi_root}/lib"
      NO_DEFAULT_PATH
      REQUIRED
    )
    if(_config STREQUAL "Debug")
      set_property(TARGET haxeon_pinned_libffi APPEND PROPERTY IMPORTED_CONFIGURATIONS DEBUG)
      set_target_properties(haxeon_pinned_libffi PROPERTIES
        IMPORTED_LOCATION_DEBUG "${HAXEON_VENDORED_LIBFFI_DEBUG_LIBRARY}")
    else()
      set_property(TARGET haxeon_pinned_libffi APPEND PROPERTY IMPORTED_CONFIGURATIONS RELEASE RELWITHDEBINFO MINSIZEREL)
      set_target_properties(haxeon_pinned_libffi PROPERTIES
        IMPORTED_LOCATION_RELEASE "${HAXEON_VENDORED_LIBFFI_RELEASE_LIBRARY}"
        IMPORTED_LOCATION_RELWITHDEBINFO "${HAXEON_VENDORED_LIBFFI_RELEASE_LIBRARY}"
        IMPORTED_LOCATION_MINSIZEREL "${HAXEON_VENDORED_LIBFFI_RELEASE_LIBRARY}")
    endif()
  endforeach()
  set_target_properties(haxeon_pinned_libffi PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "${HAXEON_VENDORED_LIBFFI_INCLUDE_DIR}"
  )
else()
  find_path(HAXEON_VENDORED_LIBFFI_INCLUDE_DIR NAMES ffi.h
    PATHS "${HAXEON_STATIC_LIBFFI_ROOT}/include"
    NO_DEFAULT_PATH
    REQUIRED
  )
  find_library(HAXEON_VENDORED_LIBFFI_LIBRARY NAMES ffi libffi ffi-8 libffi-8
    PATHS "${HAXEON_STATIC_LIBFFI_ROOT}/lib" "${HAXEON_STATIC_LIBFFI_ROOT}/lib64"
    NO_DEFAULT_PATH
    REQUIRED
  )
  add_library(haxeon_pinned_libffi STATIC IMPORTED GLOBAL)
  set_target_properties(haxeon_pinned_libffi PROPERTIES
    IMPORTED_LOCATION "${HAXEON_VENDORED_LIBFFI_LIBRARY}"
    INTERFACE_INCLUDE_DIRECTORIES "${HAXEON_VENDORED_LIBFFI_INCLUDE_DIR}"
  )
endif()
set(HAXEON_RUNTIME_SYSTEM_LIBRARIES ${CMAKE_DL_LIBS})
if(WIN32)
  list(APPEND HAXEON_RUNTIME_SYSTEM_LIBRARIES advapi32 bcrypt ws2_32)
elseif(APPLE)
  # The directory watcher's FSEvents backend (native/watch/watch.c).
  list(APPEND HAXEON_RUNTIME_SYSTEM_LIBRARIES "-framework CoreServices")
endif()
target_link_libraries(haxeon_runtime_objects PRIVATE haxeon_pinned_libffi)
if(MSVC)
  target_compile_definitions(haxeon_runtime_objects PRIVATE FFI_STATIC_BUILD)
endif()

# HashLink links hl with the plain target_link_libraries signature, which a target cannot mix with the keyword one.
target_sources(hl PRIVATE $<TARGET_OBJECTS:haxeon_runtime_objects>)
target_compile_definitions(hl PRIVATE HAXEON_EMBEDDED_RUNTIME)
target_link_libraries(hl haxeon_pinned_libffi ${HAXEON_RUNTIME_SYSTEM_LIBRARIES})

# The VM as a static library: everything in hl but main.c. C programs that host the VM themselves link it, the tests of
# the GC, the profiler and the runtime among them, and each then contains the whole VM. It is named libhl (`-lhl`;
# libhl.lib with MSVC, where hl.lib is the executable's import library).
add_library(hlvm STATIC
  "$<FILTER:$<TARGET_OBJECTS:hl>,EXCLUDE,/src/main\\.c\\.(o|obj)$>"
  $<TARGET_OBJECTS:libhl>
  $<TARGET_OBJECTS:haxeon_runtime_objects>
)
target_include_directories(hlvm INTERFACE vendor/hashlink/src)
target_compile_features(hlvm INTERFACE c_std_11)
target_link_libraries(hlvm INTERFACE haxeon_pinned_libffi ${HAXEON_RUNTIME_SYSTEM_LIBRARIES})
if(WIN32)
  target_link_libraries(hlvm INTERFACE ws2_32 user32 winmm dbghelp dxguid)
else()
  target_link_libraries(hlvm INTERFACE m dl pthread)
endif()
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
target_include_directories(haxeon_app_entry PRIVATE vendor/hashlink/src)
set_target_properties(haxeon_app_entry PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON POSITION_INDEPENDENT_CODE ON)
foreach(_property IN ITEMS COMPILE_DEFINITIONS COMPILE_OPTIONS)
  get_target_property(_value hl ${_property})
  if(_value)
    set_property(TARGET haxeon_app_entry APPEND PROPERTY ${_property} "${_value}")
  endif()
endforeach()
add_library(haxeon_app STATIC
  "$<FILTER:$<TARGET_OBJECTS:hl>,EXCLUDE,/src/main\\.c\\.(o|obj)$>"
  $<TARGET_OBJECTS:libhl>
  $<TARGET_OBJECTS:haxeon_runtime_objects>
  $<TARGET_OBJECTS:haxeon_app_entry>
)
set_target_properties(haxeon_app PROPERTIES OUTPUT_NAME haxeon-app)

# The VM library of executables compiled ahead of time (the SDK's lib/<target>/libhl-aot): hlvm with no JIT. Its objects are hlvm's
# but for the JIT's, whose entry points jit_none.c gives as a VM without the JIT (hl_module_init_aot only).
include(vendor/hashlink/cmake/hl-sources.cmake)
add_library(hlvm_jit_none OBJECT ${HL_NO_JIT_SOURCES})
target_include_directories(hlvm_jit_none PRIVATE vendor/hashlink/src)
set_target_properties(hlvm_jit_none PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON POSITION_INDEPENDENT_CODE ON)
# zlib's inflate, with which the stack traces read the compressed DWARF of release executables (native/aot/hlc_stack.c): prefixed
# and hidden, so it never meets another zlib a native library brings.
add_library(hlc_zlib OBJECT
  vendor/hashlink/include/zlib/adler32.c vendor/hashlink/include/zlib/crc32.c vendor/hashlink/include/zlib/inffast.c
  vendor/hashlink/include/zlib/inflate.c vendor/hashlink/include/zlib/inftrees.c vendor/hashlink/include/zlib/zutil.c)
target_compile_definitions(hlc_zlib PRIVATE Z_PREFIX)
set_target_properties(hlc_zlib PROPERTIES C_VISIBILITY_PRESET hidden POSITION_INDEPENDENT_CODE ON)
add_library(hlvm_aot STATIC
  "$<FILTER:$<TARGET_OBJECTS:hl>,EXCLUDE,/src/(main|jit[a-z0-9_]*)\\.c\\.(o|obj)$>"
  $<TARGET_OBJECTS:hlvm_jit_none>
  $<TARGET_OBJECTS:hlc_zlib>
  $<TARGET_OBJECTS:libhl>
  $<TARGET_OBJECTS:haxeon_runtime_objects>
)
set_target_properties(hlvm_aot PROPERTIES OUTPUT_NAME hl-aot)

# What a `--target=hlc` build's C compiles against (docs/design/AOT_BACKEND.md): the VM library without the JIT and libffi in
# lib/<target>, the target it was built for as build.Target spells it (OS-ARCH-ABI, macos-ARCH), the runtime headers and the
# generated C's fixed part (native/aot/hlc_prelude.h) in include/, and the entry point the generated C links with in src/.
string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" _sdk_arch)
if(_sdk_arch MATCHES "^(amd64|x86_64|x64)$")
  set(_sdk_arch x86_64)
elseif(_sdk_arch MATCHES "^(aarch64|arm64)$")
  set(_sdk_arch arm64)
endif()
if(WIN32)
  if(MSVC)
    set(_sdk_target "windows-${_sdk_arch}-msvc")
  else()
    set(_sdk_target "windows-${_sdk_arch}-gnu")
  endif()
elseif(APPLE)
  set(_sdk_target "macos-${_sdk_arch}")
else()
  set(_sdk_target "linux-${_sdk_arch}-gnu")
endif()
set(_sdk_headers
  vendor/hashlink/src/hl.h vendor/hashlink/src/hlc.h vendor/hashlink/src/hlmodule.h vendor/hashlink/src/hlsystem.h
  vendor/hashlink/src/opcodes.h vendor/hashlink/src/gc_write.h vendor/hashlink/src/hl_ffi.h
  vendor/hashlink/include/zlib/zlib.h vendor/hashlink/include/zlib/zconf.h native/aot/hlc_prelude.h
  native/shared/float_to_int.h)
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
# packages into its own (`haxeon dev package`). A package whose manifest says `"publish": false` is in neither.
file(GLOB _registry_manifests CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/packages/*/haxeon.json")
set(_registry_index "{\"version\": 1, \"packages\": {}}")
foreach(_registry_manifest IN LISTS _registry_manifests)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_registry_manifest}")
  file(READ "${_registry_manifest}" _registry_text)
  string(JSON _registry_publish ERROR_VARIABLE _registry_no_publish GET "${_registry_text}" publish)
  if(_registry_publish STREQUAL "OFF")
    continue()
  endif()
  get_filename_component(_registry_root "${_registry_manifest}" DIRECTORY)
  get_filename_component(_registry_name "${_registry_root}" NAME)
  string(JSON _registry_index SET "${_registry_index}" packages "${_registry_name}"
    "{\"versions\": [{\"version\": \"${HAXEON_VERSION}\", \"path\": \"${_registry_root}\"}]}")
endforeach()
file(CONFIGURE OUTPUT "${HAXEON_SDK_DIR}/registry/index.json" CONTENT "${_registry_index}\n")
set(_sdk_lib "${HAXEON_SDK_DIR}/lib/${_sdk_target}")
# The scripts native packages' CMake builds include or run (build.native.NativeCMakeProvider, NativeCache), and the Android
# toolchain installer, from the SDK's cmake/ in a checkout as in a release. Copied file by file, so the launcher's haxeon-command brings an edit to them along.
set(_sdk_native_scripts)
foreach(_script IN ITEMS haxeon-native haxeon-frame-pointers haxeon-instrument haxeon-locked haxeon-publish haxeon-real-path
    haxeon-android-toolchain)
  add_custom_command(OUTPUT "${HAXEON_SDK_DIR}/cmake/${_script}.cmake"
    COMMAND "${CMAKE_COMMAND}" -E copy "${CMAKE_SOURCE_DIR}/cmake/${_script}.cmake" "${HAXEON_SDK_DIR}/cmake/${_script}.cmake"
    COMMAND "${CMAKE_COMMAND}" -E touch "${HAXEON_SDK_DIR}/cmake/${_script}.cmake"
    DEPENDS "${CMAKE_SOURCE_DIR}/cmake/${_script}.cmake"
    VERBATIM)
  list(APPEND _sdk_native_scripts "${HAXEON_SDK_DIR}/cmake/${_script}.cmake")
endforeach()
# The SDK's project for a program compiled ahead of time without a runner: a console program's release build uses it.
set(_sdk_aot "${HAXEON_SDK_DIR}/cmake/aot/CMakeLists.txt")
add_custom_command(OUTPUT "${_sdk_aot}"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${HAXEON_SDK_DIR}/cmake/aot"
  COMMAND "${CMAKE_COMMAND}" -E copy "${CMAKE_SOURCE_DIR}/cmake/aot/CMakeLists.txt" "${_sdk_aot}"
  COMMAND "${CMAKE_COMMAND}" -E touch "${_sdk_aot}"
  DEPENDS "${CMAKE_SOURCE_DIR}/cmake/aot/CMakeLists.txt"
  VERBATIM)
list(APPEND _sdk_native_scripts "${_sdk_aot}")
if(EXISTS "${CMAKE_SOURCE_DIR}/vendor/nativekit/modules/gpu/tools/CMakeLists.txt" AND NOT CMAKE_CROSSCOMPILING)
  add_subdirectory(vendor/nativekit/modules/gpu/tools shader-tools)
  set(_shader_tool "${HAXEON_HASHLINK_OUTPUT_DIR}/nkgpu-shaders${CMAKE_EXECUTABLE_SUFFIX}")
  add_custom_command(OUTPUT "${_shader_tool}"
    COMMAND "${CMAKE_COMMAND}" "-DFROM=$<TARGET_FILE:nkgpu-shaders>" "-DTO=${_shader_tool}"
      -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    DEPENDS nkgpu-shaders "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    VERBATIM)
endif()

add_custom_target(haxeon-sdk ALL
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${_sdk_lib}" "${HAXEON_SDK_DIR}/include" "${HAXEON_SDK_DIR}/src"
    "${HAXEON_SDK_DIR}/cmake"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:hlvm>" "${_sdk_lib}/${CMAKE_STATIC_LIBRARY_PREFIX}hl${CMAKE_STATIC_LIBRARY_SUFFIX}"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:hlvm_aot>" "${_sdk_lib}/${CMAKE_STATIC_LIBRARY_PREFIX}hl-aot${CMAKE_STATIC_LIBRARY_SUFFIX}"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:haxeon_app>" "${_sdk_lib}/${CMAKE_STATIC_LIBRARY_PREFIX}haxeon-app${CMAKE_STATIC_LIBRARY_SUFFIX}"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:haxeon_pinned_libffi>" "${_sdk_lib}/${CMAKE_STATIC_LIBRARY_PREFIX}ffi${CMAKE_STATIC_LIBRARY_SUFFIX}"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${_sdk_headers} "${HAXEON_SDK_DIR}/include"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${CMAKE_SOURCE_DIR}/native/app/haxeon_app.c"
    "${CMAKE_SOURCE_DIR}/native/aot/hlc_main.c" "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack.c" "${HAXEON_SDK_DIR}/src"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${CMAKE_SOURCE_DIR}/cmake/sdk/HaxeonConfig.cmake"
    "${CMAKE_SOURCE_DIR}/cmake/sdk/HaxeonApp.cmake" "${_sdk_generated}/HaxeonConfigVersion.cmake" "${HAXEON_SDK_DIR}/cmake"
  DEPENDS hlvm hlvm_aot haxeon_app ${_sdk_native_scripts} "${CMAKE_SOURCE_DIR}/native/app/haxeon_app.c" "${CMAKE_SOURCE_DIR}/native/aot/hlc_main.c"
    "${CMAKE_SOURCE_DIR}/native/aot/hlc_stack.c" "${CMAKE_SOURCE_DIR}/cmake/sdk/HaxeonConfig.cmake"
    "${CMAKE_SOURCE_DIR}/cmake/sdk/HaxeonApp.cmake"
  COMMENT "Staging the Haxeon SDK in ${HAXEON_SDK_DIR}"
  VERBATIM
)

if(TARGET nkgpu-shaders)
  add_custom_target(haxeon-shader-tool DEPENDS "${_shader_tool}")
  add_dependencies(haxeon-sdk haxeon-shader-tool)
endif()

include(cmake/haxeon-platforms.cmake)

# The GC and JIT test helpers are not part of the default build: the build presets build haxeon-native-tests with
# haxeon-native for the test scripts, and the bootstrap builds haxeon-native alone. jit_native_properties, which haxeon-native
# lists, is built either way.
add_subdirectory(tests/native EXCLUDE_FROM_ALL)

# The wasm32 runtimes committed in stdlib/haxeon/wasm: haxeon-wasm-runtime and haxeon-wasm-runtime-check.
include(cmake/haxeon-wasm-runtime.cmake)

# The haxeon command: the VM with an entry point that runs the Haxeon CLI's bytecode (native/haxeon_main.c), which is
# compiled here from the CLI's sources with the pinned Haxe, or with the self-hosted compiler (HAXEON_SELF_HOSTED_CLI). With
# neither, only hl is built.
set(HAXEON_PINNED_HAXE "${CMAKE_SOURCE_DIR}/.tools/haxe/haxe${CMAKE_EXECUTABLE_SUFFIX}")
set(HAXEON_PROGRAM_STAGING_DIR "${CMAKE_BINARY_DIR}/hashlink-staging")
set(HAXEON_PROGRAMS hl hlprof-live)
# HAXEON_SELF_HOSTED_CLI builds the CLI with the checked-in self-hosted compiler (bootstrap/compiler.hl) on the VM built
# here, as scripts/check-self-hosting.hx builds tools.HaxeonCli: it needs no Haxe and compiles in 6 s where the pinned Haxe
# takes 12 s, but starts only once hl is linked. The Windows presets turn it on; elsewhere it is off. The committed
# compiler must be able to compile the current sources, which check-self-hosting checks before a merge.
option(HAXEON_SELF_HOSTED_CLI "Compile haxeon-cli.hl with bootstrap/compiler.hl instead of the pinned Haxe" OFF)
if(HAXEON_SELF_HOSTED_CLI OR EXISTS "${HAXEON_PINNED_HAXE}")
  set(HAXEON_CLI_BYTECODE "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-cli.hl")
  add_executable(haxeon native/haxeon_main.c native/haxeon_vm_main.c)
  target_include_directories(haxeon PRIVATE vendor/hashlink/src)
  target_link_libraries(haxeon PRIVATE "$<LINK_LIBRARY:WHOLE_ARCHIVE,hlvm>")
  set_target_properties(haxeon PROPERTIES ENABLE_EXPORTS ON C_STANDARD 11 C_STANDARD_REQUIRED ON)
  haxeon_use_unix_main_stack(haxeon)
  # HashLink's main.c is compiled as hl compiles it.
  foreach(_property IN ITEMS COMPILE_DEFINITIONS COMPILE_OPTIONS)
    get_target_property(_value hl ${_property})
    if(_value)
      set_property(TARGET haxeon APPEND PROPERTY ${_property} "${_value}")
    endif()
  endforeach()
  # On Apple Silicon a JIT needs the allow-jit entitlement, as the HashLink build signs hl (the same condition as its
  # HL_JIT_AARCH64, which is not visible here).
  if(APPLE AND ((CMAKE_OSX_ARCHITECTURES MATCHES "arm64" AND NOT CMAKE_OSX_ARCHITECTURES MATCHES "x86_64")
      OR (NOT CMAKE_OSX_ARCHITECTURES AND CMAKE_SYSTEM_PROCESSOR MATCHES "aarch64|arm64")))
    add_custom_command(TARGET haxeon POST_BUILD
      COMMAND codesign --force --sign - --entitlements
        "${CMAKE_SOURCE_DIR}/vendor/hashlink/other/osx/hl_jit.entitlements" "$<TARGET_FILE:haxeon>"
      COMMENT "Signing haxeon with allow-jit entitlement"
    )
  endif()
  list(APPEND HAXEON_PROGRAMS haxeon)

  # The CLI's bytecode, rebuilt when a source the compiler reads or the compiler that builds it changes.
  set(_haxeon_cli_staged "${HAXEON_PROGRAM_STAGING_DIR}/haxeon-cli.hl")
  if(HAXEON_SELF_HOSTED_CLI)
    # The sources the self-hosted compiler reads, listed as scripts/check-self-hosting.hx lists them: relative to the
    # checkout, in byte order.
    set(_haxeon_cli_sources)
    set(_haxeon_cli_source_list)
    foreach(_root IN ITEMS src stdlib lib/haxeon-io)
      file(GLOB_RECURSE _root_sources CONFIGURE_DEPENDS RELATIVE "${CMAKE_SOURCE_DIR}" "${CMAKE_SOURCE_DIR}/${_root}/*.hx")
      list(APPEND _haxeon_cli_source_list ${_root_sources})
    endforeach()
    list(SORT _haxeon_cli_source_list)
    list(TRANSFORM _haxeon_cli_source_list PREPEND "${CMAKE_SOURCE_DIR}/" OUTPUT_VARIABLE _haxeon_cli_sources)
    list(JOIN _haxeon_cli_source_list "\n" _haxeon_cli_source_text)
    set(_haxeon_cli_sources_file "${CMAKE_BINARY_DIR}/haxeon-cli-sources.txt")
    file(CONFIGURE OUTPUT "${_haxeon_cli_sources_file}" CONTENT "${_haxeon_cli_source_text}\n")
    add_custom_command(OUTPUT "${_haxeon_cli_staged}"
      COMMAND "$<TARGET_FILE:hl>" "${CMAKE_SOURCE_DIR}/bootstrap/compiler.hl" --build-mode=release --entry=tools.HaxeonCli
        --root=src --root=stdlib --root=lib/haxeon-io "--sources-file=${_haxeon_cli_sources_file}"
        "--output=${_haxeon_cli_staged}"
      WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
      DEPENDS ${_haxeon_cli_sources} "${_haxeon_cli_sources_file}" "${CMAKE_SOURCE_DIR}/bootstrap/compiler.hl" hl
        "$<TARGET_FILE:hl>"
      COMMENT "Compiling the Haxeon CLI with the self-hosted compiler"
      VERBATIM
    )
    # The compiler worker's bytecode, which a build otherwise compiles into the compile server's session directory before
    # its first compile (build.execution.CompilerClient; 17 to 29 s on Windows): compiled here while the CLI is, with the
    # arguments the CLI uses (HAXEON_WORKER_ARGUMENTS, build.CompilerSources.selfHostedFlags), and published beside the VM
    # with the stamp the CLI checks before copying it instead (build.CompilerSources.prebuiltWorker). haxeon-native builds
    # it; haxeon-command, which every launch brings up to date, does not. The stamp covers every file of the roots, so they
    # are all inputs. Four steps (cmake/haxeon-compiler-server.cmake): a snapshot of the files' sizes and times, then the
    # compile and the stamp side by side, then the publication, which checks the snapshot again. The VM only runs the
    # compiler, so it is ordered before the steps (by the target reference in COMMAND) without being an input of theirs.
    include("${CMAKE_SOURCE_DIR}/cmake/haxeon-compiler-server.cmake")
    file(GLOB_RECURSE _haxeon_worker_inputs CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/src/*" "${CMAKE_SOURCE_DIR}/stdlib/*"
      "${CMAKE_SOURCE_DIR}/lib/haxeon-io/*")
    set(HAXEON_PREBUILT_WORKER "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon-compiler-server.hl")
    set(_worker_dir "${CMAKE_BINARY_DIR}/compiler-server")
    set(_worker_script "${CMAKE_SOURCE_DIR}/cmake/haxeon-compiler-server.cmake")
    set(_worker_script_arguments "-DCHECKOUT=${CMAKE_SOURCE_DIR}" "-DCOMPILER=${CMAKE_SOURCE_DIR}/bootstrap/compiler.hl"
      "-DSNAPSHOT=${_worker_dir}/snapshot.txt" "-DEXTRA=${_haxeon_cli_sources_file}" "-DSTAMP=${_worker_dir}/stamp.txt")
    set(_worker_inputs ${_haxeon_worker_inputs} "${_haxeon_cli_sources_file}" "${CMAKE_SOURCE_DIR}/bootstrap/compiler.hl"
      "${_worker_script}")
    # Eight steps read the sources in parts, side by side, before the snapshot: on a fresh checkout the virus scanner checks
    # each file on its first read, which costs the stamp and each compile seconds when they read them one at a time.
    set(_worker_warmed)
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
    add_custom_command(OUTPUT "${_worker_dir}/snapshot.txt"
      COMMAND "${CMAKE_COMMAND}" -E make_directory "${_worker_dir}"
      COMMAND "${CMAKE_COMMAND}" -DMODE=snapshot ${_worker_script_arguments} -P "${_worker_script}"
      WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
      DEPENDS ${_worker_inputs} ${_worker_warmed}
      COMMENT "Recording the compiler worker's sources"
      VERBATIM
    )
    add_custom_command(OUTPUT "${_worker_dir}/program.hl"
      COMMAND "$<TARGET_FILE:hl>" "${CMAKE_SOURCE_DIR}/bootstrap/compiler.hl" ${HAXEON_WORKER_ARGUMENTS}
        "--sources-file=${_haxeon_cli_sources_file}" "--output=${_worker_dir}/program.hl"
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
    add_custom_command(OUTPUT "${HAXEON_PREBUILT_WORKER}" "${HAXEON_PREBUILT_WORKER}.sources"
      COMMAND "${CMAKE_COMMAND}" -DMODE=publish ${_worker_script_arguments} "-DFROM=${_worker_dir}/program.hl"
        "-DTO=${HAXEON_PREBUILT_WORKER}" -P "${_worker_script}"
      WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
      DEPENDS "${_worker_dir}/program.hl" "${_worker_dir}/stamp.txt" "${_worker_dir}/snapshot.txt" "${_worker_script}"
        "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
      COMMENT "Publishing the compiler worker"
      VERBATIM
    )
    add_custom_target(haxeon-compiler-server DEPENDS "${HAXEON_PREBUILT_WORKER}")
    # The snapshot and the stamp need no VM, so their own target lets them run from the start of the native build, while
    # the C compiles do; reading the sources first also spares the two compiles that read them later the virus scanner's
    # first-read checks. A command two targets share is ordered after what both of them depend on, so not after hl.
    add_custom_target(haxeon-compiler-server-sources DEPENDS "${_worker_dir}/snapshot.txt" "${_worker_dir}/stamp.txt")
  else()
    file(GLOB_RECURSE _haxeon_cli_sources CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/src/*.hx" "${CMAKE_SOURCE_DIR}/lib/*.hx")
    add_custom_command(OUTPUT "${_haxeon_cli_staged}"
      COMMAND "${HAXEON_PINNED_HAXE}" --cwd "${CMAKE_SOURCE_DIR}" common.hxml -main tools.HaxeonCli -hl "${_haxeon_cli_staged}"
      DEPENDS ${_haxeon_cli_sources} "${CMAKE_SOURCE_DIR}/common.hxml" "${HAXEON_PINNED_HAXE}"
      COMMENT "Compiling the Haxeon CLI"
      VERBATIM
    )
  endif()
  add_custom_command(OUTPUT "${HAXEON_CLI_BYTECODE}"
    COMMAND "${CMAKE_COMMAND}" "-DFROM=${_haxeon_cli_staged}" "-DTO=${HAXEON_CLI_BYTECODE}"
      -P "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    DEPENDS "${_haxeon_cli_staged}" "${CMAKE_SOURCE_DIR}/cmake/haxeon-replace.cmake"
    COMMENT "Publishing the Haxeon CLI"
    VERBATIM
  )
  # Only this target lists the bytecode. Ninja gives a custom command order-only dependencies on every target the target it
  # is attached to depends on, so attached to haxeon-native or haxeon-command the stock Haxe compile (the longest step of a
  # cold build) waited for the whole VM; here it starts as soon as the build does.
  add_custom_target(haxeon-cli DEPENDS "${HAXEON_CLI_BYTECODE}")
else()
  message(STATUS "No pinned Haxe at ${HAXEON_PINNED_HAXE} and HAXEON_SELF_HOSTED_CLI is off: building hl without the haxeon "
    "command. Turn on HAXEON_SELF_HOSTED_CLI, or fetch the pinned Haxe with "
    "`cmake -DHAXEON_BOOTSTRAP_HAXE=ON -P cmake/Bootstrap.cmake` (scripts/bootstrap-tools.sh off Windows)")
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

# Instrumented native builds link the function hooks from the SDK's lib/<target>: hlprof_penter.lib for /Gh /GH on Windows,
# libhlprof_hooks.a for the compiler's -finstrument-functions on Linux.
foreach(_hooks IN ITEMS hlprof_penter hlprof_hooks)
  if(TARGET ${_hooks})
    set_target_properties(${_hooks} PROPERTIES ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/hashlink-lib")
    # The hooks are HashLink's targets, defined in its directory: a target of this one copies them.
    add_custom_target(${_hooks}-sdk ALL
      COMMAND "${CMAKE_COMMAND}" -E make_directory "${_sdk_lib}"
      COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:${_hooks}>" "${_sdk_lib}"
      DEPENDS ${_hooks}
      VERBATIM)
  endif()
endforeach()

add_custom_target(haxeon-native DEPENDS ${HAXEON_PUBLISHED_PROGRAMS} hldump hlvm jit_native_properties
  haxeon-sdk)
# What the haxeon launchers bring up to date before running it: the command and the CLI's bytecode.
if(TARGET haxeon)
  add_custom_target(haxeon-command DEPENDS "${HAXEON_HASHLINK_OUTPUT_DIR}/haxeon${CMAKE_EXECUTABLE_SUFFIX}"
    ${_sdk_native_scripts} ${_shader_tool})
  add_dependencies(haxeon-native haxeon-cli)
  add_dependencies(haxeon-command haxeon-cli)
endif()
if(TARGET haxeon-compiler-server)
  add_dependencies(haxeon-native haxeon-compiler-server haxeon-compiler-server-sources)
endif()
foreach(_hooks IN ITEMS hlprof_penter hlprof_hooks)
  if(TARGET ${_hooks})
    add_dependencies(haxeon-native ${_hooks}-sdk)
  endif()
endforeach()
