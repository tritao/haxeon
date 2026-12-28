# haxeon_read_libffi_version(<prefix> <libffi source directory>): the version of the vendored libffi, from its configure.ac, as
# the names its include/ffi.h.in has for it: <prefix>_STRING (3.8.0) and <prefix>_NUMBER (30800). libffi's own configure
# fills them in; the builds that compile its sources with CMake (cmake/libffi-msvc.cmake, native/android/cpp) read them here, and
# are configured again when the submodule changes.
function(haxeon_read_libffi_version prefix source)
  set(_file "${source}/configure.ac")
  if(NOT EXISTS "${_file}")
    message(FATAL_ERROR "pinned libffi submodule is missing; run git submodule update --init vendor/libffi")
  endif()
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_file}")
  file(READ "${_file}" _text)
  if(NOT _text MATCHES "AC_INIT\\(\\[libffi\\],\\[(([0-9]+)\\.([0-9]+)\\.([0-9]+))\\]")
    message(FATAL_ERROR "Could not read libffi version from ${_file}")
  endif()
  set(${prefix}_STRING "${CMAKE_MATCH_1}" PARENT_SCOPE)
  math(EXPR _number "${CMAKE_MATCH_2} * 10000 + ${CMAKE_MATCH_3} * 100 + ${CMAKE_MATCH_4}")
  set(${prefix}_NUMBER "${_number}" PARENT_SCOPE)
endfunction()
