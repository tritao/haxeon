# The nativekit package's "headless" variant (its haxeon.toml): NativeKit's nativekit_io, for programs without windows
# (vendor/nativekit/docs/decisions/0024-headless-async-io-subsystem.md). It takes the place of the library nativekit: the
# bindings load that name, and what it lacks fails only where a program calls it. With HAXEON_STATIC_LIBRARIES, which a
# program compiled ahead of time sets (cmake/aot), nativekit_io is a static library for its executable instead.
cmake_minimum_required(VERSION 3.21)
project(haxeon_nativekit_headless LANGUAGES C CXX)

include("${CMAKE_CURRENT_SOURCE_DIR}/../cmake/NativeKitPackage.cmake")

if(HAXEON_STATIC_LIBRARIES)
    set(NK_BUILD_SHARED OFF CACHE BOOL "Build NativeKit as a shared library" FORCE)
else()
    set(NK_BUILD_SHARED ON CACHE BOOL "Build NativeKit as a shared library")
endif()
set(NK_BUILD_HEADLESS ON CACHE BOOL "Build nativekit_io" FORCE)
set(NK_BUILD_GPU OFF CACHE BOOL "Build NativeKit's GPU module" FORCE)
set(NK_BUILD_TESTS OFF CACHE BOOL "Build NativeKit tests" FORCE)
set(NK_BUILD_EXAMPLES OFF CACHE BOOL "Build NativeKit examples" FORCE)
add_subdirectory("${NATIVEKIT_SOURCE_DIR}" nativekit EXCLUDE_FROM_ALL)
if(HAXEON_STATIC_LIBRARIES)
    # The runtime finds these by name, to trace NativeKit (native/runtime/native_trace.c).
    set_target_properties(nativekit_io PROPERTIES HAXEON_STATIC_SYMBOLS "^nk_(set_trace_sink|time_now_ns)$")
    return()
endif()
# The library with windows is configured but not built, and must not claim the same file.
set_target_properties(nativekit PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY "$<1:${CMAKE_BINARY_DIR}/unused>"
    RUNTIME_OUTPUT_DIRECTORY "$<1:${CMAKE_BINARY_DIR}/unused>"
    ARCHIVE_OUTPUT_DIRECTORY "$<1:${CMAKE_BINARY_DIR}/unused>")
nativekit_output_to_package(nativekit_io)
set_target_properties(nativekit_io PROPERTIES OUTPUT_NAME nativekit)
add_custom_target(haxeon_nativekit_headless DEPENDS nativekit_io)

# A package that builds on NativeKit's windows (canvas, audio, credentials) finds this in place of its targets.
if(PROJECT_IS_TOP_LEVEL)
    file(WRITE "${CMAKE_BINARY_DIR}/NativeKitPackageConfig.cmake" [[
set(NativeKitPackage_FOUND FALSE)
set(NativeKitPackage_NOT_FOUND_MESSAGE
    "this project is built with the headless haxeon-nativekit (nativeVariants, or nativeFeatures that ask only for \"io\"), which has no windows, GPU, audio or credentials")
]])
endif()
