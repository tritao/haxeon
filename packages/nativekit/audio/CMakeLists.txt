# The nativekit package's "audio" variant (its haxeon.toml): NativeKit's core, which the audio module builds on, without
# the GPU module or a window backend, so nothing here needs OpenGL or GTK. On Linux, nativekit's window functions report
# that there is no backend; on macOS and Windows it has the system's, which needs no further dependency.
cmake_minimum_required(VERSION 3.21)
project(haxeon_nativekit_audio LANGUAGES C CXX)

include("${CMAKE_CURRENT_SOURCE_DIR}/../cmake/NativeKitPackage.cmake")

set(NK_BUILD_SHARED ON CACHE BOOL "Build NativeKit as a shared library")
set(NK_BUILD_CORE ON CACHE BOOL "Build the full GUI nativekit library" FORCE)
set(NK_BUILD_GPU OFF CACHE BOOL "Build NativeKit's GPU module" FORCE)
set(NK_BUILD_HEADLESS OFF CACHE BOOL "Build nativekit_io" FORCE)
set(NK_BUILD_SHADER_TOOLS OFF CACHE BOOL "Build the native GPU shader driver" FORCE)
set(NK_BUILD_TESTS OFF CACHE BOOL "Build NativeKit tests" FORCE)
set(NK_BUILD_EXAMPLES OFF CACHE BOOL "Build NativeKit examples" FORCE)
# NativeKit looks for GTK with pkg-config and builds its windowless backend without it. A normal variable, so that the
# other directories of an app's graph still find theirs.
set(CMAKE_DISABLE_FIND_PACKAGE_PkgConfig TRUE)
add_subdirectory("${NATIVEKIT_SOURCE_DIR}" nativekit)
unset(CMAKE_DISABLE_FIND_PACKAGE_PkgConfig)
nativekit_output_to_package(nativekit)
add_custom_target(haxeon_nativekit_audio DEPENDS nativekit)

if(PROJECT_IS_TOP_LEVEL)
    nativekit_export_package(NativeKitTargets)
endif()
