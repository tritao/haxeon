# The native host module of a web app (docs/design/PROJECT_BUILDS.md, Web runner): its native packages built with Emscripten
# into one module, whose linear memory the app's program (the guest, a wasm32 or wasm-gc module) imports, and whose exports
# are the C functions the program calls. HaxeonApp.cmake includes this file when the toolchain is Emscripten; a project that
# builds a host from targets of its own includes it directly.
#
#   haxeon_add_web_host(<target> [EXPORTS <file.json>] [NATIVE_TARGETS <target>...] [SOURCES <source>...]
#     [MEMORY_MODE <mode>] [PACKAGES <package>...] [DIRECTORY <directory>])
#
# makes <target>, written as host.js and host.wasm in the host directory, host/ of the build directory, which the web runner
# bundles as it is: anything else a page needs from the host (fonts, say) can be copied there too. Without NATIVE_TARGETS it
# adds every native package the fragment lists (haxeon_add_native_packages) and links each package's libraries. EXPORTS is the
# JSON list of the functions the host exports (by default the fragment's HAXEON_WEB_EXPORTS, which `haxeon build` writes from
# the program's imports). SOURCES adds C or C++ of the app's own to the host.
#
# One project can make several hosts of the same packages, which are then compiled once: MEMORY_MODE is the host's own in place
# of HAXEON_WEB_MEMORY_MODE, PACKAGES the fragment's packages it links in place of all of them, and DIRECTORY where it is
# written in place of host/, which only one host can have.
#
# Host and program share one memory by a contract, which the host directory's haxeon_memory_contract.json describes for the
# compiler (`--wasm-memory-contract`) and the host's haxeon_memory_contract_* exports describe to haxeon-host.js:
# - partitioned (v1, for wasm32): the host's heap from address 0 below NativeKit's bounded host allocator's limit
#   (NK_WASM_HOST_HEAP_LIMIT), the program's memory from there to the end of fixed memory (HAXEON_WEB_MEMORY_SIZE).
# - host-managed (v2, for wasm-gc): guest objects live in the engine's GC heap rather than linear memory, so the host uses
#   Emscripten's own native allocator with dynamic memory growth (ALLOW_MEMORY_GROWTH=1) and no NativeKit::wasm_host_allocator.
#   Guest FFI scratch buffers, NativeArena allocations, and host-owned shared byte regions (UI scene store, audio worklets) are
#   allocated explicitly from Emscripten's allocator.

set(HAXEON_WEB_MEMORY_MODE "partitioned" CACHE STRING
  "Web host linear memory mode: partitioned (v1, wasm32) or host-managed (v2, wasm-gc)")
set(HAXEON_WEB_MEMORY_SIZE 268435456 CACHE STRING "Bytes of the fixed linear memory a wasm32 web host and program share")
set(HAXEON_WEB_INITIAL_MEMORY 16777216 CACHE STRING "Initial linear memory bytes for a host-managed (wasm-gc) web host")
set(HAXEON_WEB_MAXIMUM_MEMORY 0 CACHE STRING "Maximum linear memory bytes for a host-managed (wasm-gc) web host (0 = Emscripten default)")

function(haxeon_add_web_host target)
  cmake_parse_arguments(PARSE_ARGV 1 HOST "" "EXPORTS;MEMORY_MODE;DIRECTORY" "NATIVE_TARGETS;SOURCES;PACKAGES")
  if(HOST_MEMORY_MODE)
    set(HAXEON_WEB_MEMORY_MODE "${HOST_MEMORY_MODE}")
  endif()
  if(NOT EMSCRIPTEN)
    message(FATAL_ERROR "haxeon_add_web_host(${target}) builds with Emscripten: configure with emcmake")
  endif()
  if(NOT HAXEON_WEB_MEMORY_MODE STREQUAL "partitioned" AND NOT HAXEON_WEB_MEMORY_MODE STREQUAL "host-managed")
    message(FATAL_ERROR "HAXEON_WEB_MEMORY_MODE (${HAXEON_WEB_MEMORY_MODE}) must be \"partitioned\" or \"host-managed\"")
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
    get_property(_packages_added GLOBAL PROPERTY HAXEON_WEB_PACKAGES_ADDED)
    if(NOT _packages_added)
      haxeon_add_native_packages(TOOLCHAIN_OUTPUT)
      set_property(GLOBAL PROPERTY HAXEON_WEB_PACKAGES_ADDED TRUE)
    endif()
    if(NOT HOST_PACKAGES)
      set(HOST_PACKAGES ${HAXEON_PACKAGES})
    endif()
    # The libraries a package's manifest names (native.cmake.libraries, or its target), which the program's imports bind.
    foreach(_package IN LISTS HOST_PACKAGES)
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

  set(_directory "${CMAKE_BINARY_DIR}/host")
  if(HOST_DIRECTORY)
    set(_directory "${HOST_DIRECTORY}")
  endif()
  file(MAKE_DIRECTORY "${_directory}")

  if(HAXEON_WEB_MEMORY_MODE STREQUAL "partitioned")
    if(NOT TARGET NativeKit::wasm_host_allocator)
      message(FATAL_ERROR "A partitioned (wasm32) web app's native host keeps its heap below the program's memory with "
        "NativeKit's bounded host allocator: add the haxeon-nativekit package to the app's dependencies")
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
    set(_contract_version 1)
    set(_contract_host_limit ${_host_limit})
    set(_contract_guest_base ${_host_limit})
    set(_contract_guest_limit ${HAXEON_WEB_MEMORY_SIZE})
    set(_contract_memory_size ${HAXEON_WEB_MEMORY_SIZE})
    set(_allocator_libs NativeKit::wasm_host_allocator)
    set(_memory_link_options
      "-sINITIAL_MEMORY=${HAXEON_WEB_MEMORY_SIZE}"
      "-sALLOW_MEMORY_GROWTH=0")
  else()
    set(_partial_init 1)
    if(HAXEON_WEB_INITIAL_MEMORY MATCHES "^[1-9][0-9]*$")
      math(EXPR _partial_init "${HAXEON_WEB_INITIAL_MEMORY} % 65536")
    endif()
    if(_partial_init)
      message(FATAL_ERROR "HAXEON_WEB_INITIAL_MEMORY (${HAXEON_WEB_INITIAL_MEMORY}) must be whole 64 KiB pages")
    endif()
    set(_max_memory ${HAXEON_WEB_MAXIMUM_MEMORY})
    if(NK_AUDIO_WEB_WORKLETS AND _max_memory STREQUAL "0")
      # Shared WebAssembly.Memory (pthreads/AudioWorklets) requires an explicit maximum.
      set(_max_memory ${HAXEON_WEB_MEMORY_SIZE})
    endif()
    if(NOT _max_memory STREQUAL "0")
      set(_partial_max 1)
      if(_max_memory MATCHES "^[1-9][0-9]*$")
        math(EXPR _partial_max "${_max_memory} % 65536")
      endif()
      if(_partial_max OR _max_memory LESS HAXEON_WEB_INITIAL_MEMORY)
        message(FATAL_ERROR "HAXEON_WEB_MAXIMUM_MEMORY (${_max_memory}) must be 0 or whole 64 KiB pages >= HAXEON_WEB_INITIAL_MEMORY (${HAXEON_WEB_INITIAL_MEMORY})")
      endif()
    endif()
    set(_contract_version 2)
    set(_contract_host_limit 0)
    set(_contract_guest_base 0)
    set(_contract_guest_limit 0)
    set(_contract_memory_size ${_max_memory})
    set(_allocator_libs "")
    set(_memory_link_options
      "-sINITIAL_MEMORY=${HAXEON_WEB_INITIAL_MEMORY}"
      "-sALLOW_MEMORY_GROWTH=1")
    if(NOT _max_memory STREQUAL "0")
      list(APPEND _memory_link_options "-sMAXIMUM_MEMORY=${_max_memory}")
    endif()
  endif()

  file(CONFIGURE OUTPUT "${_directory}/haxeon_memory_contract.json" @ONLY CONTENT [[
{
  "name": "nativekit-haxeon-linear-memory",
  "version": @_contract_version@,
  "address_model": "wasm32",
  "page_size": 65536,
  "host_base": 0,
  "host_limit": @_contract_host_limit@,
  "guest_base": @_contract_guest_base@,
  "guest_limit": @_contract_guest_limit@,
  "memory_size": @_contract_memory_size@
}
]])

  add_executable(${target} "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/haxeon_web_host.c" ${HOST_SOURCES})
  set_target_properties(${target} PROPERTIES OUTPUT_NAME host RUNTIME_OUTPUT_DIRECTORY "${_directory}")
  target_compile_definitions(${target} PRIVATE
    HAXEON_WEB_MEMORY_CONTRACT_VERSION=${_contract_version}
    HAXEON_WEB_HOST_LIMIT=${_contract_host_limit}
    HAXEON_WEB_MEMORY_SIZE=${_contract_memory_size})
  target_compile_options(${target} PRIVATE "$<$<CONFIG:Release>:-Oz>")
  target_link_libraries(${target} PRIVATE ${_libraries} ${_allocator_libs})
  set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${HOST_EXPORTS}")
  # The program's callbacks into native code are added to the function table at run time (haxeon-host.js, callback_create).
  target_link_options(${target} PRIVATE
    "$<$<CONFIG:Release>:-Oz>"
    "$<$<CONFIG:Release>:--closure=1>"
    "-sDEFAULT_LIBRARY_FUNCS_TO_INCLUDE=$getFullscreenElement"
    "-sENVIRONMENT=web,worker"
    ${_memory_link_options}
    "-sEXPORTED_FUNCTIONS=@${HOST_EXPORTS}"
    "-sEXPORTED_RUNTIME_METHODS=addFunction,removeFunction"
    "-sALLOW_TABLE_GROWTH=1"
    "-sNO_EXIT_RUNTIME=1")
endfunction()
