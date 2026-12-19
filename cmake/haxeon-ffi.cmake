# Dynamic C FFI dispatch (native/ffi) and its pinned static libffi dependency.
# Included from the root CMakeLists.txt only when HAXEON_ENABLE_FFI is ON, keeping the core runtime
# (haxeon_runtime_objects) free of libffi headers, defines, and link dependencies.

set(HAXEON_STATIC_LIBFFI_ROOT "${CMAKE_SOURCE_DIR}/.tools/libffi-static")
get_property(_multi_config GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
string(TOLOWER "${CMAKE_BUILD_TYPE}" _haxeon_build_type_lower)
string(TOLOWER "${CMAKE_C_COMPILER_ARCHITECTURE_ID}" _haxeon_msvc_arch)
if(NOT _haxeon_msvc_arch)
  string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" _haxeon_msvc_arch)
endif()
if(MSVC AND NOT _multi_config AND NOT _haxeon_build_type_lower STREQUAL "debug"
    AND CMAKE_SIZEOF_VOID_P EQUAL 8 AND _haxeon_msvc_arch MATCHES "^(x64|x86_64|amd64)$")
  # The default Windows x64 preset compiles libffi itself, with its own flags and CRT, alongside the VM.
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
  )
  find_library(HAXEON_VENDORED_LIBFFI_LIBRARY NAMES ffi libffi ffi-8 libffi-8
    PATHS "${HAXEON_STATIC_LIBFFI_ROOT}/lib" "${HAXEON_STATIC_LIBFFI_ROOT}/lib64"
    NO_DEFAULT_PATH
  )
  if(NOT HAXEON_VENDORED_LIBFFI_INCLUDE_DIR OR NOT HAXEON_VENDORED_LIBFFI_LIBRARY)
    message(FATAL_ERROR
      "HAXEON_ENABLE_FFI=ON, but pinned libffi was not found under ${HAXEON_STATIC_LIBFFI_ROOT}. "
      "Run scripts/bootstrap-tools.sh to build it, or pass -DHAXEON_ENABLE_FFI=OFF to build without dynamic FFI.")
  endif()
  add_library(haxeon_pinned_libffi STATIC IMPORTED GLOBAL)
  set_target_properties(haxeon_pinned_libffi PROPERTIES
    IMPORTED_LOCATION "${HAXEON_VENDORED_LIBFFI_LIBRARY}"
    INTERFACE_INCLUDE_DIRECTORIES "${HAXEON_VENDORED_LIBFFI_INCLUDE_DIR}"
  )
endif()

add_library(haxeon_ffi_objects OBJECT ${HAXEON_FFI_SOURCES})
set_target_properties(haxeon_ffi_objects PROPERTIES
  POSITION_INDEPENDENT_CODE ON
  C_STANDARD 11
  C_STANDARD_REQUIRED ON
)
target_include_directories(haxeon_ffi_objects PRIVATE vendor/hashlink/src)
target_compile_definitions(haxeon_ffi_objects PRIVATE HL_LIBHL_IN_VM)
if(CMAKE_C_COMPILER_ID STREQUAL "MSVC")
  target_compile_options(haxeon_ffi_objects PRIVATE /experimental:c11atomics)
endif()
if(MSVC)
  target_compile_definitions(haxeon_ffi_objects PRIVATE FFI_STATIC_BUILD)
endif()
target_link_libraries(haxeon_ffi_objects PRIVATE haxeon_pinned_libffi)
