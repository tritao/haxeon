cmake_minimum_required(VERSION 3.24)

# The pinned libffi for MSVC x64 in a build of its own, which cmake/libffi.cmake configures, builds, tests and installs for each
# CRT that a Debug or multi-config build of Haxeon links. Upstream has no native MSVC or CMake project, but its x86-64 Windows
# backend includes MASM source; cmake/libffi-msvc.cmake builds it, here and in the default Windows build.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL" CACHE STRING
  "MSVC runtime used by the Haxeon libffi archive")

project(haxeon_pinned_libffi LANGUAGES C)

set(HAXEON_LIBFFI_NO_RUNTIME_CHECKS ON)
set(HAXEON_LIBFFI_INSTALL ON)
include("${CMAKE_CURRENT_LIST_DIR}/../libffi-msvc.cmake")

enable_testing()
set_target_properties(haxeon_libffi_smoke PROPERTIES EXCLUDE_FROM_ALL OFF)
target_compile_options(haxeon_libffi_smoke PRIVATE "$<$<CONFIG:Debug>:/O2>")
add_test(NAME libffi-smoke COMMAND haxeon_libffi_smoke)
set_tests_properties(libffi-smoke PROPERTIES TIMEOUT 30)
