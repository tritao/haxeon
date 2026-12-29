# Haxeon's SDK as a CMake package (docs/design/SDK_LAYOUT.md): find_package(Haxeon) gives an app's runner the VM libraries of
# the platform it builds for, haxeon_add_app and haxeon_add_c_executable (HaxeonApp.cmake).
#
#   Haxeon::app   the JIT VM with the app entry point (lib/<target>/libhaxeon-app)
#   Haxeon::vm    the JIT VM alone (lib/<target>/libhl)
#   Haxeon::aot   the VM without the JIT, for code compiled ahead of time (lib/<target>/libhl-aot)
#   Haxeon::debug what of Haxeon::aot debugs another process, for a program that does (lib/<target>/libhl-debug)
#   Haxeon::stack the stack traces of a release build compiled ahead of time (lib/<target>/libhaxeon-stack)
#   Haxeon::ffi   the pinned libffi the VMs call natives through
#
# Each VM library brings what a program that links it needs: Haxeon::ffi, the system's libraries and, on Windows, the main
# thread's stack size. Haxeon::app and Haxeon::aot, whose programs start at the SDK's wide entry points (src/haxeon_app.c), bring
# MinGW's -municode too.
#
# Libraries are per target (`lib/linux-x86_64-gnu/`, `lib/windows-x86_64-msvc/`, ...), named as `platform.Target` spells them.

cmake_minimum_required(VERSION 3.24)

get_filename_component(HAXEON_SDK_DIR "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)

# Android's and the web's runners build native packages only, with the SDK's prebuilt host on Android and the app's own native
# host module on the web (HaxeonWebHost.cmake); neither links the desktop VM.
if(ANDROID OR EMSCRIPTEN)
  include("${CMAKE_CURRENT_LIST_DIR}/HaxeonApp.cmake")
  return()
endif()

include("${CMAKE_CURRENT_LIST_DIR}/HaxeonTarget.cmake")
haxeon_target_triple(HAXEON_TARGET)
set(HAXEON_LIBRARY_DIR "${HAXEON_SDK_DIR}/lib/${HAXEON_TARGET}")

if(NOT EXISTS "${HAXEON_LIBRARY_DIR}")
  set(Haxeon_FOUND FALSE)
  set(Haxeon_NOT_FOUND_MESSAGE "This Haxeon SDK (${HAXEON_SDK_DIR}) has no libraries for ${HAXEON_TARGET}")
  return()
endif()

if(NOT TARGET Haxeon::app)
  foreach(_library IN ITEMS app:haxeon-app vm:hl aot:hl-aot)
    string(REPLACE ":" ";" _parts "${_library}")
    list(GET _parts 0 _name)
    list(GET _parts 1 _file)
    add_library(Haxeon::${_name} STATIC IMPORTED)
    set_target_properties(Haxeon::${_name} PROPERTIES
      IMPORTED_LOCATION "${HAXEON_LIBRARY_DIR}/${CMAKE_STATIC_LIBRARY_PREFIX}${_file}${CMAKE_STATIC_LIBRARY_SUFFIX}"
      INTERFACE_INCLUDE_DIRECTORIES "${HAXEON_SDK_DIR}/include"
      INTERFACE_LINK_LIBRARIES "Haxeon::ffi;${HAXEON_VM_SYSTEM_LIBRARIES}"
      INTERFACE_LINK_OPTIONS "${HAXEON_MAIN_STACK_OPTIONS}")
  endforeach()
  add_library(Haxeon::debug STATIC IMPORTED)
  set_target_properties(Haxeon::debug PROPERTIES IMPORTED_LOCATION
    "${HAXEON_LIBRARY_DIR}/${CMAKE_STATIC_LIBRARY_PREFIX}hl-debug${CMAKE_STATIC_LIBRARY_SUFFIX}")
  add_library(Haxeon::stack STATIC IMPORTED)
  set_target_properties(Haxeon::stack PROPERTIES IMPORTED_LOCATION
    "${HAXEON_LIBRARY_DIR}/${CMAKE_STATIC_LIBRARY_PREFIX}haxeon-stack${CMAKE_STATIC_LIBRARY_SUFFIX}")
  if(MINGW)
    set_property(TARGET Haxeon::app Haxeon::aot APPEND PROPERTY INTERFACE_LINK_OPTIONS -municode)
  endif()
  set(_haxeon_ffi_library "${HAXEON_LIBRARY_DIR}/${CMAKE_STATIC_LIBRARY_PREFIX}ffi${CMAKE_STATIC_LIBRARY_SUFFIX}")
  if(EXISTS "${_haxeon_ffi_library}")
    add_library(Haxeon::ffi STATIC IMPORTED)
    set_target_properties(Haxeon::ffi PROPERTIES
      IMPORTED_LOCATION "${_haxeon_ffi_library}"
      INTERFACE_INCLUDE_DIRECTORIES "${HAXEON_SDK_DIR}/include")
  else()
    # SDK was built with HAXEON_ENABLE_FFI=OFF: expose an empty interface target so app/AOT rules stay uniform.
    add_library(Haxeon::ffi INTERFACE IMPORTED)
  endif()
endif()

include("${CMAKE_CURRENT_LIST_DIR}/HaxeonApp.cmake")
