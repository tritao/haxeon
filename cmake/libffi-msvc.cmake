# The pinned libffi (vendor/libffi) as a static library target of the including build, for MSVC x64: haxeon_libffi, ffi.lib.
#
# The default Windows preset includes it (cmake/haxeon-ffi.cmake), so libffi compiles with that build's own flags and CRT, in
# parallel with the rest of it, instead of in a tree of its own that the bootstrap configures, builds, tests and installs first.
# cmake/libffi/CMakeLists.txt is that tree, for a build with a Debug configuration, which includes it with these set:
#
#   HAXEON_LIBFFI_NO_RUNTIME_CHECKS   compile the Debug configuration without the /RTC1 of CMake's Debug flags, which libffi's
#                                     hand-built call frames must not get (ffiw64.c disables stack checks around them), and
#                                     optimized, as upstream does; the Debug CRT (/MDd) stays
#   HAXEON_LIBFFI_INSTALL             add install rules for the library and its headers
#
# The flags are the directory's, so NO_RUNTIME_CHECKS is for a build of its own.

string(TOLOWER "${CMAKE_C_COMPILER_ARCHITECTURE_ID}" _libffi_arch)
if(NOT _libffi_arch)
  string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" _libffi_arch)
endif()
if(NOT MSVC OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8 OR NOT _libffi_arch MATCHES "^(x64|x86_64|amd64)$")
  message(FATAL_ERROR "cmake/libffi-msvc.cmake builds libffi for MSVC x64 only (got ${_libffi_arch})")
endif()

set(_libffi_build_dir "${CMAKE_CURRENT_LIST_DIR}/libffi")
set(_libffi_source_dir "${CMAKE_CURRENT_LIST_DIR}/../vendor/libffi")
get_filename_component(_libffi_source_dir "${_libffi_source_dir}" ABSOLUTE)
include("${CMAKE_CURRENT_LIST_DIR}/libffi-version.cmake")
haxeon_read_libffi_version(_libffi_version "${_libffi_source_dir}")
if(HAXEON_LIBFFI_NO_RUNTIME_CHECKS)
  string(REPLACE "/RTC1" "" CMAKE_C_FLAGS_DEBUG "${CMAKE_C_FLAGS_DEBUG}")
endif()
set(_libffi_include_dir "${CMAKE_BINARY_DIR}/libffi/include")
file(MAKE_DIRECTORY "${_libffi_include_dir}")

# The public header's version constants come from the vendored release. A function, so the names ffi.h.in substitutes stay out of
# the including scope.
function(_haxeon_libffi_header)
  set(VERSION "${_libffi_version_STRING}")
  set(FFI_VERSION_STRING "${_libffi_version_STRING}")
  set(FFI_VERSION_NUMBER "${_libffi_version_NUMBER}")
  set(TARGET X86_WIN64)
  set(HAVE_LONG_DOUBLE 0)
  set(FFI_EXEC_TRAMPOLINE_TABLE 0)
  configure_file("${_libffi_source_dir}/include/ffi.h.in" "${_libffi_include_dir}/ffi.h" @ONLY)
endfunction()
_haxeon_libffi_header()
configure_file("${_libffi_source_dir}/src/x86/ffitarget.h" "${_libffi_include_dir}/ffitarget.h" COPYONLY)
configure_file("${_libffi_build_dir}/fficonfig.h" "${_libffi_include_dir}/fficonfig.h" COPYONLY)

set(_libffi_asm_file "${CMAKE_BINARY_DIR}/libffi/win64_intel.asm")
set(_libffi_asm_object "${CMAKE_BINARY_DIR}/libffi/win64_intel.obj")
find_program(LIBFFI_ML64_EXECUTABLE ml64 REQUIRED)
add_custom_command(
  OUTPUT "${_libffi_asm_object}"
  COMMAND "${CMAKE_COMMAND}"
    "-DMSVC_C_COMPILER=${CMAKE_C_COMPILER}"
    "-DINPUT_FILE=${_libffi_source_dir}/src/x86/win64_intel.S"
    "-DOUTPUT_FILE=${_libffi_asm_file}"
    "-DGENERATED_INCLUDE_DIR=${_libffi_include_dir}"
    "-DLIBFFI_SOURCE_DIR=${_libffi_source_dir}"
    -P "${_libffi_build_dir}/PreprocessMasm.cmake"
  COMMAND "${LIBFFI_ML64_EXECUTABLE}" /nologo /c "/Fo${_libffi_asm_object}" "${_libffi_asm_file}"
  DEPENDS
    "${_libffi_source_dir}/src/x86/win64_intel.S"
    "${_libffi_source_dir}/src/x86/asmnames.h"
    "${_libffi_source_dir}/src/x86/ffitarget.h"
    "${_libffi_source_dir}/include/ffi_cfi.h"
    "${_libffi_include_dir}/ffi.h"
    "${_libffi_include_dir}/ffitarget.h"
    "${_libffi_include_dir}/fficonfig.h"
    "${_libffi_build_dir}/PreprocessMasm.cmake"
  VERBATIM
)
set_source_files_properties("${_libffi_asm_object}" PROPERTIES GENERATED TRUE EXTERNAL_OBJECT TRUE)

add_library(haxeon_libffi STATIC
  "${_libffi_source_dir}/src/prep_cif.c"
  "${_libffi_source_dir}/src/types.c"
  "${_libffi_source_dir}/src/raw_api.c"
  "${_libffi_source_dir}/src/java_raw_api.c"
  "${_libffi_source_dir}/src/closures.c"
  "${_libffi_source_dir}/src/tramp.c"
  "${_libffi_source_dir}/src/x86/ffiw64.c"
  "${_libffi_asm_object}"
)
set_target_properties(haxeon_libffi PROPERTIES OUTPUT_NAME ffi ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/libffi")
target_compile_definitions(haxeon_libffi PUBLIC FFI_STATIC_BUILD)
target_include_directories(haxeon_libffi
  PUBLIC "${_libffi_include_dir}"
  PRIVATE "${_libffi_source_dir}/include" "${_libffi_source_dir}/src" "${_libffi_source_dir}/src/x86")

if(HAXEON_LIBFFI_NO_RUNTIME_CHECKS)
  target_compile_options(haxeon_libffi PRIVATE "$<$<CONFIG:Debug>:/O2>")
endif()
if(HAXEON_LIBFFI_INSTALL)
  install(TARGETS haxeon_libffi ARCHIVE DESTINATION lib)
  install(FILES "${_libffi_include_dir}/ffi.h" "${_libffi_include_dir}/ffitarget.h" DESTINATION include)
endif()

# The standalone build's ctest smoke test; elsewhere built only on request: `cmake --build <build> --target haxeon_libffi_smoke`.
add_executable(haxeon_libffi_smoke EXCLUDE_FROM_ALL "${_libffi_build_dir}/smoke.c")
target_link_libraries(haxeon_libffi_smoke PRIVATE haxeon_libffi)
