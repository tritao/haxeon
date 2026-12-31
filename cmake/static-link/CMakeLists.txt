# The static libraries of the native.cmake packages linked into a console program's release build, and what linking them
# takes: `haxeon build` configures this project (build.native.NativeCMakeProvider.lowerStaticForAot), builds
# haxeon_static_link_probe, and links the program itself with Ninja (build.native.AotNinjaBuilder) by the link manifest
# (build.native.StaticLinkManifest):
#
#   - static-link-<CONFIG>.tsv in the build directory, written here: each library's static archive and the pattern of the
#     symbols it keeps, the compilers, and the sources a program linking them needs;
#   - the probe's link line, which CMake's file API reports: the archives, those they build on, the system libraries,
#     frameworks and link flags, in link order, and whether the C++ driver links them.
#
# STATIC_PACKAGES lists the packages, each `NAME|SOURCE|LIBRARY=TARGET...`: SOURCE is its CMake project, added here with
# HAXEON_STATIC_LIBRARIES on, and TARGET the static library that stands in for the LIBRARY its bindings name. A target's
# HAXEON_STATIC_SYMBOLS property is the pattern of the functions something else finds by name.
cmake_minimum_required(VERSION 3.24)
project(haxeon_static_link C CXX)

if(NOT STATIC_PACKAGES)
  message(FATAL_ERROR "haxeon static-link needs -DSTATIC_PACKAGES=NAME|SOURCE|LIBRARY=TARGET;...")
endif()
find_package(Haxeon REQUIRED CONFIG)

set(HAXEON_STATIC_LIBRARIES ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
# The C runtime of the SDK's libraries, whatever the configuration (unless overridden for Debug CRT builds).
if(NOT DEFINED CMAKE_MSVC_RUNTIME_LIBRARY OR CMAKE_MSVC_RUNTIME_LIBRARY STREQUAL "")
  set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreadedDLL)
endif()
# So the program's link drops what it does not use of them.
if(MSVC)
  add_compile_options(/Gy /Gw)
else()
  add_compile_options(-ffunction-sections -fdata-sections)
endif()

set(_libraries)
foreach(_package IN LISTS STATIC_PACKAGES)
  string(REPLACE "|" ";" _package "${_package}")
  list(POP_FRONT _package _package_name _package_source)
  add_subdirectory("${_package_source}" "packages/${_package_name}" EXCLUDE_FROM_ALL)
  list(APPEND _libraries ${_package})
endforeach()

# A program of no code, linked as the real one is: building it builds the libraries and all they depend on.
file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/probe.c" CONTENT "int main( void ) { return 0; }\n")
add_executable(haxeon_static_link_probe EXCLUDE_FROM_ALL "${CMAKE_BINARY_DIR}/probe.c")
set_target_properties(haxeon_static_link_probe PROPERTIES RUNTIME_OUTPUT_DIRECTORY "$<1:${CMAKE_BINARY_DIR}>")

set(_manifest "compiler\tc\t${CMAKE_C_COMPILER}\ncompiler\tcxx\t${CMAKE_CXX_COMPILER}\n")
foreach(_entry IN LISTS _libraries)
  string(REPLACE "=" ";" _entry "${_entry}")
  list(GET _entry 0 _library)
  list(GET _entry 1 _target)
  target_link_libraries(haxeon_static_link_probe PRIVATE ${_target})
  string(APPEND _manifest "library\t${_library}\t$<TARGET_FILE:${_target}>\t$<TARGET_PROPERTY:${_target},HAXEON_STATIC_SYMBOLS>\n")
endforeach()

if(MINGW)
  # The C++ runtime and winpthreads too, which Windows does not have; the system's DLLs have only import libraries.
  target_link_options(haxeon_static_link_probe PRIVATE -static)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # The C++ runtime goes in too, where the toolchain has it as an archive, so that the program needs only the C library.
  include(CheckCXXSourceCompiles)
  set(CMAKE_REQUIRED_LINK_OPTIONS -static-libstdc++ -static-libgcc)
  check_cxx_source_compiles("#include <string>\nint main(int n, char **v) { return std::string(v[0]).size() == 0; }"
    HAXEON_STATIC_CXX_RUNTIME)
  unset(CMAKE_REQUIRED_LINK_OPTIONS)
  if(HAXEON_STATIC_CXX_RUNTIME)
    target_link_options(haxeon_static_link_probe PRIVATE -static-libstdc++ -static-libgcc)
    string(APPEND _manifest "source\t${HAXEON_SDK_DIR}/src/hlc_cxx_terminate.cpp\n")
  endif()
endif()
file(GENERATE OUTPUT "${CMAKE_BINARY_DIR}/static-link-$<CONFIG>.tsv" CONTENT "${_manifest}")
