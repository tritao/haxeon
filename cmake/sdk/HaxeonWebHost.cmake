# The native host module of a web app (docs/design/PROJECT_BUILDS.md, Web runner): its native packages built with Emscripten
# into one module, whose linear memory the app's program (the guest, a wasm32 or wasm-gc module) imports, and whose exports
# are the C functions the program calls. HaxeonApp.cmake includes this file when the toolchain is Emscripten; a project that
# builds a host from targets of its own includes it directly.
#
#   haxeon_add_web_host(<target> [EXPORTS <file.json>] [NATIVE_TARGETS <target>...] [SOURCES <source>...])
#
# makes <target>, written as host.js and host.wasm in the host directory, host/ of the build directory, which the web runner
# bundles as it is: anything else a page needs from the host (fonts, say) can be copied there too. Without NATIVE_TARGETS it
# adds every native package the fragment lists (haxeon_add_native_packages) and links each package's libraries. EXPORTS is the
# JSON list of the functions the host exports (by default the fragment's HAXEON_WEB_EXPORTS, which `haxeon build` writes from
# the program's imports). SOURCES adds C or C++ of the app's own to the host.
#
# Host and program share one memory by a contract, which the host directory's haxeon_memory_contract.json describes for the
# compiler (`--wasm-memory-contract`) and the host's haxeon_memory_contract_* exports describe to haxeon-host.js: the host's heap
# from address 0 below NativeKit's bounded host allocator's limit (NK_WASM_HOST_HEAP_LIMIT), the program's memory from there to
# the end of memory (HAXEON_WEB_MEMORY_SIZE). The allocator keeps the host's malloc below its limit, so a host needs NativeKit in
# its graph, whose nativekit package every native package for the web builds on.

set(HAXEON_WEB_MEMORY_SIZE 268435456 CACHE STRING "Bytes of the linear memory a web app's host and program share")

function(haxeon_add_web_host target)
  cmake_parse_arguments(PARSE_ARGV 1 HOST "" "EXPORTS" "NATIVE_TARGETS;SOURCES")
  if(NOT EMSCRIPTEN)
    message(FATAL_ERROR "haxeon_add_web_host(${target}) builds with Emscripten: configure with emcmake")
  endif()
  if(NOT HOST_EXPORTS)
    set(HOST_EXPORTS "${HAXEON_WEB_EXPORTS}")
  endif()
  if(NOT HOST_EXPORTS)
    message(FATAL_ERROR "haxeon_add_web_host(${target}) has no exports: include the fragment haxeon build generates, or pass "
      "EXPORTS")
  endif()
  set(_libraries ${HOST_NATIVE_TARGETS})
  if(NOT HOST_NATIVE_TARGETS)
    haxeon_add_native_packages(TOOLCHAIN_OUTPUT)
    # The libraries a package's manifest names (native.cmake.libraries, or its target), which the program's imports bind.
    foreach(_package IN LISTS HAXEON_PACKAGES)
      foreach(_library IN LISTS HAXEON_PACKAGE_${_package}_LIBRARIES)
        set(_type "")
        if(TARGET ${_library})
          get_target_property(_type ${_library} TYPE)
        endif()
        if(NOT TARGET ${_library} OR NOT _type MATCHES "LIBRARY$")
          message(FATAL_ERROR "Native package ${_package} names ${_library} as a library, which is no library target of its "
            "CMake project, so the web host cannot link it")
        endif()
        list(APPEND _libraries ${_library})
      endforeach()
    endforeach()
  endif()
  if(NOT TARGET NativeKit::wasm_host_allocator)
    message(FATAL_ERROR "A web app's native host keeps its heap below the program's memory with NativeKit's bounded host "
      "allocator: add the haxeon-nativekit package to the app's dependencies")
  endif()
  set(_host_limit ${NK_WASM_HOST_HEAP_LIMIT})
  set(_partial_page 1)
  if(HAXEON_WEB_MEMORY_SIZE MATCHES "^[1-9][0-9]*$")
    math(EXPR _partial_page "${HAXEON_WEB_MEMORY_SIZE} % 65536")
  endif()
  if(_partial_page OR NOT HAXEON_WEB_MEMORY_SIZE GREATER _host_limit)
    message(FATAL_ERROR "HAXEON_WEB_MEMORY_SIZE (${HAXEON_WEB_MEMORY_SIZE}) must be whole 64 KiB pages above the host's heap "
      "limit, NK_WASM_HOST_HEAP_LIMIT (${_host_limit})")
  endif()

  set(_directory "${CMAKE_BINARY_DIR}/host")
  file(MAKE_DIRECTORY "${_directory}")
  file(CONFIGURE OUTPUT "${_directory}/haxeon_memory_contract.json" @ONLY CONTENT [[
{
  "name": "nativekit-haxeon-linear-memory",
  "version": 1,
  "address_model": "wasm32",
  "page_size": 65536,
  "host_base": 0,
  "host_limit": @_host_limit@,
  "guest_base": @_host_limit@,
  "guest_limit": @HAXEON_WEB_MEMORY_SIZE@,
  "memory_size": @HAXEON_WEB_MEMORY_SIZE@
}
]])

  add_executable(${target} "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/haxeon_web_host.c" ${HOST_SOURCES})
  set_target_properties(${target} PROPERTIES OUTPUT_NAME host RUNTIME_OUTPUT_DIRECTORY "${_directory}")
  target_compile_definitions(${target} PRIVATE HAXEON_WEB_HOST_LIMIT=${_host_limit}
    HAXEON_WEB_MEMORY_SIZE=${HAXEON_WEB_MEMORY_SIZE})
  target_compile_options(${target} PRIVATE "$<$<CONFIG:Release>:-Oz>")
  target_link_libraries(${target} PRIVATE ${_libraries} NativeKit::wasm_host_allocator)
  set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${HOST_EXPORTS}")
  # The memory is fixed: the program's part starts where the host's heap ends. The program's callbacks into native code are added
  # to the function table at run time (haxeon-host.js, callback_create).
  target_link_options(${target} PRIVATE
    "$<$<CONFIG:Release>:-Oz>"
    "$<$<CONFIG:Release>:--closure=1>"
    "-sDEFAULT_LIBRARY_FUNCS_TO_INCLUDE=$getFullscreenElement"
    "-sENVIRONMENT=web"
    "-sINITIAL_MEMORY=${HAXEON_WEB_MEMORY_SIZE}"
    "-sALLOW_MEMORY_GROWTH=0"
    "-sEXPORTED_FUNCTIONS=@${HOST_EXPORTS}"
    "-sEXPORTED_RUNTIME_METHODS=addFunction,removeFunction"
    "-sALLOW_TABLE_GROWTH=1"
    "-sNO_EXIT_RUNTIME=1")
endfunction()
