# Building with Haxeon's SDK (docs/design/PROJECT_BUILDS.md, SDK_LAYOUT.md): haxeon_add_app, which an app's runner's
# CMakeLists.txt calls after the generated fragment and find_package(Haxeon), and haxeon_add_c_executable, an executable from
# the C of a program compiled ahead of time, which haxeon_add_app uses for a release build.
#
#   haxeon_add_app(<target> [MODULE <path.hl>] [NATIVE_TARGETS <target>...])
#
# makes the executable <target> in app/ of the build directory, after every native package the fragment lists
# (haxeon_add_native_packages), whose shared libraries it finds at run time. On Linux and Windows the executable, its module and
# the libraries sit together in app/ ($ORIGIN, or the executable's directory, which Windows searches first). On macOS the app
# is a bundle, app/<target>.app, named and identified by the fragment's HAXEON_APP_NAME, _ID and _VERSION: the executable in
# Contents/MacOS, the module in Contents/Resources (native/app/haxeon_app_main.c looks there), the libraries in
# Contents/Frameworks (@executable_path/../Frameworks). The runner gives the bundle its Info.plist template
# (MACOSX_BUNDLE_INFO_PLIST). The executable is either the JIT VM started on the app's module (by default the fragment's
# HAXEON_MODULE), copied as <target>.hl, or, when the fragment gives HAXEON_MODULE_C (a release build), the program compiled
# ahead of time: the C the compiler wrote there, built by haxeon_add_c_executable (docs/design/AOT_BACKEND.md).
#
# The fragment is data: HAXEON_MODULE or HAXEON_MODULE_C, HAXEON_BUILD_ID (the program's build id, kept beside it),
# HAXEON_APP_NAME/ID/VERSION, and per package in HAXEON_PACKAGES (dependencies first)
# HAXEON_PACKAGE_<name>_SOURCE and _TARGET.

# Adds each native package the fragment lists to this graph, dependencies first, with their shared libraries in
# LIBRARY_DIRECTORY (app/ by default), and sets HAXEON_NATIVE_TARGETS in the caller to their targets. Packages' own tests stay
# out of an app's build.
function(haxeon_add_native_packages)
  cmake_parse_arguments(PARSE_ARGV 0 NATIVE "TOOLCHAIN_OUTPUT" "LIBRARY_DIRECTORY" "")
  if(NOT NATIVE_LIBRARY_DIRECTORY)
    set(NATIVE_LIBRARY_DIRECTORY "${CMAKE_BINARY_DIR}/app")
  endif()
  # Variables of this function, so a runner's own tests keep the runner's setting. The policy makes the packages' option() and
  # include(CTest) take them, whatever version of CMake they ask for.
  set(CMAKE_POLICY_DEFAULT_CMP0077 NEW)
  set(BUILD_TESTING OFF)
  # Windows DLLs are runtime output, other shared libraries library output.
  if(NOT NATIVE_TOOLCHAIN_OUTPUT)
    set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${NATIVE_LIBRARY_DIRECTORY}")
    set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${NATIVE_LIBRARY_DIRECTORY}")
  endif()
  set(_targets)
  foreach(_package IN LISTS HAXEON_PACKAGES)
    if(DEFINED HAXEON_PACKAGE_${_package}_SOURCE)
      add_subdirectory("${HAXEON_PACKAGE_${_package}_SOURCE}" "${CMAKE_BINARY_DIR}/packages/${_package}")
    elseif(DEFINED HAXEON_PACKAGE_${_package}_SOURCES)
      set(_target "${HAXEON_PACKAGE_${_package}_TARGET}")
      if(EMSCRIPTEN)
        add_library(${_target} STATIC ${HAXEON_PACKAGE_${_package}_SOURCES})
      else()
        add_library(${_target} SHARED ${HAXEON_PACKAGE_${_package}_SOURCES})
        if(ANDROID)
          set_target_properties(${_target} PROPERTIES OUTPUT_NAME "${_package}")
        else()
          set_target_properties(${_target} PROPERTIES PREFIX "" SUFFIX ".hdll" OUTPUT_NAME "${_package}")
        endif()
        if(APPLE)
          target_link_options(${_target} PRIVATE -undefined dynamic_lookup)
        elseif(MSVC)
          if(DEFINED CMAKE_MSVC_RUNTIME_LIBRARY AND NOT CMAKE_MSVC_RUNTIME_LIBRARY STREQUAL "")
            set(_haxeon_msvc_rt "${CMAKE_MSVC_RUNTIME_LIBRARY}")
          else()
            set(_haxeon_msvc_rt MultiThreadedDLL)
          endif()
          set_target_properties(${_target} PROPERTIES MSVC_RUNTIME_LIBRARY "${_haxeon_msvc_rt}")
        endif()
      endif()
      target_include_directories(${_target} PRIVATE ${HAXEON_PACKAGE_${_package}_INCLUDES} "${HAXEON_SDK_DIR}/include")
      if(DEFINED HAXEON_PACKAGE_${_package}_STANDARD AND NOT HAXEON_PACKAGE_${_package}_STANDARD STREQUAL "")
        set(_std "${HAXEON_PACKAGE_${_package}_STANDARD}")
        if(_std MATCHES "^c\\+\\+")
          if(MSVC)
            target_compile_options(${_target} PRIVATE $<$<COMPILE_LANGUAGE:CXX>:/std:${_std}>)
          else()
            target_compile_options(${_target} PRIVATE $<$<COMPILE_LANGUAGE:CXX>:-std=${_std}>)
          endif()
        else()
          if(NOT MSVC)
            target_compile_options(${_target} PRIVATE $<$<COMPILE_LANGUAGE:C>:-std=${_std}>)
          endif()
        endif()
      endif()
    endif()
    list(APPEND _targets ${HAXEON_PACKAGE_${_package}_TARGET})
  endforeach()
  set(HAXEON_NATIVE_TARGETS ${_targets} PARENT_SCOPE)
endfunction()

if(EMSCRIPTEN)
  include("${CMAKE_CURRENT_LIST_DIR}/HaxeonWebHost.cmake")
endif()
if(ANDROID OR EMSCRIPTEN)
  return()
endif()

# The libraries come from HaxeonConfig.cmake (find_package(Haxeon)), which includes this file.
if(NOT TARGET Haxeon::app)
  message(FATAL_ERROR "HaxeonApp.cmake is part of the Haxeon package: use find_package(Haxeon)")
endif()

#   haxeon_add_c_executable(<target> SOURCES_DIR <dir> [DEVELOPMENT | OPTIMIZED_DEBUG] [EXPORTS] [DSYM <path>])
#
# makes the executable <target> of a program compiled ahead of time (`--target=hlc`): the C the compiler wrote in <dir>, with
# the SDK's entry points (haxeon_app.c, which run hlc_main.c's haxeon_app_run) and stack capture, linked against the VM without the JIT. A release build (the default) is optimized
# and lets the C compiler inline generated functions, whose frames the stack capture restores from the debug information; on
# Linux its DWARF is compressed and its symbol table dropped. DEVELOPMENT builds quickly and inlines nothing (-O0,
# HLC_EXACT_FRAMES), so its frames are the JIT's one for one. OPTIMIZED_DEBUG is a release build with full debug information,
# which keeps its DWARF and symbol table as the compiler wrote them, for debugging what ships. Configure with no build type or
# Release: the flags here set the optimization. On macOS `dsymutil` then writes the executable's DWARF, which its stack traces
# read, to DSYM (by default the executable's path with `.dSYM`).
#
# The program has only what it uses of the VM: the C names each native it calls, so the linker drops the rest. A HashLink
# library (.hdll) finds the VM's functions by name in the executable, which then has all of them and exports them: when the
# program loads one, or opens libraries by names it has at run time (natives.txt, which the compiler writes), or with
# EXPORTS, for a program with native libraries of its own beside it. What debugs another process (Haxeon::debug) is never among
# them: it is linked only where the C names its natives (runtime.ProcessDebug).
function(haxeon_add_c_executable target)
  cmake_parse_arguments(PARSE_ARGV 1 C "DEVELOPMENT;OPTIMIZED_DEBUG;EXPORTS" "SOURCES_DIR;DSYM" "")
  if(C_DEVELOPMENT AND C_OPTIMIZED_DEBUG)
    message(FATAL_ERROR "haxeon_add_c_executable(${target}): DEVELOPMENT or OPTIMIZED_DEBUG, not both")
  endif()
  if(NOT C_SOURCES_DIR)
    message(FATAL_ERROR "haxeon_add_c_executable(${target}) needs SOURCES_DIR, the directory --target=hlc wrote")
  endif()
  file(GLOB _sources CONFIGURE_DEPENDS "${C_SOURCES_DIR}/*.c")
  if(NOT _sources)
    message(FATAL_ERROR "haxeon_add_c_executable(${target}): no C sources in ${C_SOURCES_DIR}; --target=hlc writes them")
  endif()
  # Read again when a compile changes it.
  set(_natives "${C_SOURCES_DIR}/natives.txt")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_natives}")
  file(STRINGS "${_natives}" _loads REGEX "^(hashlink .*|open)$")
  if(_loads)
    set(C_EXPORTS ON)
  endif()
  add_executable(${target} ${_sources} "${HAXEON_SDK_DIR}/src/haxeon_app.c" "${HAXEON_SDK_DIR}/src/hlc_main.c")
  target_include_directories(${target} PRIVATE "${C_SOURCES_DIR}")
  # The debug information is part of the module options, by mode (HaxeonTarget.cmake): nothing is added to it here.
  if(C_DEVELOPMENT)
    target_compile_options(${target} PRIVATE ${HAXEON_C_MODULE_FULL_DEBUG_OPTIONS})
    target_compile_definitions(${target} PRIVATE HLC_EXACT_FRAMES)
  elseif(C_OPTIMIZED_DEBUG)
    target_compile_options(${target} PRIVATE ${HAXEON_C_MODULE_FULL_DEBUG_OPTIONS})
  else()
    target_compile_options(${target} PRIVATE ${HAXEON_C_MODULE_OPTIONS})
  endif()
  if(MSVC)
    target_compile_options(${target} PRIVATE $<IF:$<BOOL:${C_DEVELOPMENT}>,/Od,/O2>)
  else()
    target_compile_options(${target} PRIVATE $<IF:$<BOOL:${C_DEVELOPMENT}>,-O0,-O2>)
    if(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND NOT C_DEVELOPMENT)
      haxeon_target_architecture(_haxeon_arch)
      if(_haxeon_arch STREQUAL "x86_64")
        target_compile_options(${target} PRIVATE -fno-plt)
      endif()
    endif()
  endif()
  # The stack traces are the same for every program, so a release build links them as the SDK built them (Haxeon::stack); a
  # development build's exact frames are another build of the same file.
  if(C_DEVELOPMENT)
    target_sources(${target} PRIVATE
      "${HAXEON_SDK_DIR}/src/hlc_stack.c"
      "${HAXEON_SDK_DIR}/src/hlc_stack_symbols.c"
      "${HAXEON_SDK_DIR}/src/hlc_stack_dwarf.c"
      "${HAXEON_SDK_DIR}/src/hlc_stack_unwind.c")
  else()
    target_link_libraries(${target} PRIVATE Haxeon::stack)
  endif()
  # The DLL C runtime, as the SDK's libraries are built with (or the caller's CMAKE_MSVC_RUNTIME_LIBRARY for Debug CRT builds).
  if(DEFINED CMAKE_MSVC_RUNTIME_LIBRARY AND NOT CMAKE_MSVC_RUNTIME_LIBRARY STREQUAL "")
    set(_haxeon_msvc_rt "${CMAKE_MSVC_RUNTIME_LIBRARY}")
  else()
    set(_haxeon_msvc_rt MultiThreadedDLL)
  endif()
  set_target_properties(${target} PROPERTIES C_STANDARD 11 C_EXTENSIONS ON MSVC_RUNTIME_LIBRARY "${_haxeon_msvc_rt}"
    ENABLE_EXPORTS ${C_EXPORTS})
  # libhl is linked statically: its functions are referenced directly, not through a DLL's import table.
  if(WIN32)
    target_compile_definitions(${target} PRIVATE HL_IMPORT=extern)
  endif()
  # Before the VM, whose functions it calls.
  target_link_libraries(${target} PRIVATE Haxeon::debug)
  if(NOT C_EXPORTS)
    target_link_libraries(${target} PRIVATE Haxeon::aot)
    if(APPLE)
      target_link_options(${target} PRIVATE -Wl,-dead_strip)
    elseif(NOT WIN32)
      target_link_options(${target} PRIVATE -Wl,--gc-sections)
    endif()
  else()
    haxeon_link_whole_archive(${target} Haxeon::aot)
  endif()
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    target_link_options(${target} PRIVATE -Wl,--as-needed)
  endif()
  # With MSVC the link writes the PDB the stack traces read in both modes; identical functions are not
  # folded and the link is not incremental, so each generated function keeps an address of its own, with no jump thunk.
  if(MSVC)
    target_link_options(${target} PRIVATE /DEBUG /INCREMENTAL:NO /OPT:REF /OPT:NOICF)
  elseif(APPLE AND C_EXPORTS)
    target_link_options(${target} PRIVATE -Wl,-export_dynamic)
  elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND NOT C_DEVELOPMENT AND NOT C_OPTIMIZED_DEBUG)
    # The DWARF compressed with zlib, which the stack traces inflate and gdb, perf and addr2line read as it is; then the
    # symbol table and .debug_aranges dropped, as the traces name frames from the module image and read only the line
    # tables and inline records. The dynamic symbols a HashLink library resolves the VM by stay.
    target_link_options(${target} PRIVATE -Wl,--compress-debug-sections=zlib)
    set(_objcopy "${CMAKE_OBJCOPY}")
    if(NOT _objcopy)
      set(_objcopy objcopy)
    endif()
    add_custom_command(TARGET ${target} POST_BUILD
      COMMAND "${_objcopy}" --strip-all "--keep-section=!.debug_aranges" "--keep-section=.debug_*" "$<TARGET_FILE:${target}>"
      VERBATIM)
  endif()
  # Apple's linker leaves the DWARF in the object files; the stack traces (native/aot/hlc_stack.c) read what `dsymutil` gathers
  # from them, in every mode.
  if(APPLE)
    set(_dsymutil "${CMAKE_DSYMUTIL}")
    if(NOT _dsymutil)
      set(_dsymutil dsymutil)
    endif()
    set(_dsym "${C_DSYM}")
    if(NOT _dsym)
      set(_dsym "$<TARGET_FILE:${target}>.dSYM")
    endif()
    add_custom_command(TARGET ${target} POST_BUILD COMMAND "${_dsymutil}" "$<TARGET_FILE:${target}>" -o "${_dsym}" VERBATIM)
  endif()
endfunction()

# Adds <target>-<name>, part of the default build, which copies FROM to TO, a path in <target>'s directory or bundle, when FROM
# or the program changed. A command's OUTPUT cannot name a target's directory, so a stamp stands in for TO.
function(haxeon_copy_beside target name from to comment)
  set(_stamp "${CMAKE_CURRENT_BINARY_DIR}/CMakeFiles/${target}-${name}.stamp")
  get_property(_multi_config GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
  if(_multi_config)
    set(_stamp "${CMAKE_CURRENT_BINARY_DIR}/CMakeFiles/${target}-${name}-$<CONFIG>.stamp")
  endif()
  add_custom_command(OUTPUT "${_stamp}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "$<PATH:GET_PARENT_PATH,${to}>"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${from}" "${to}"
    COMMAND "${CMAKE_COMMAND}" -E touch "${_stamp}"
    DEPENDS "${from}" ${target}
    COMMENT "${comment}"
    VERBATIM)
  add_custom_target(${target}-${name} ALL DEPENDS "${_stamp}")
endfunction()

function(haxeon_add_app target)
  cmake_parse_arguments(PARSE_ARGV 1 APP "" "MODULE" "NATIVE_TARGETS")
  if(NOT APP_MODULE)
    set(APP_MODULE "${HAXEON_MODULE}")
  endif()
  if(NOT APP_MODULE AND NOT HAXEON_MODULE_C)
    message(FATAL_ERROR "haxeon_add_app(${target}) has no module: include the fragment haxeon build generates, or pass MODULE")
  endif()
  # The bundle is named after the target, so its libraries' directory is known before the target exists.
  set(_output "${CMAKE_BINARY_DIR}/app")
  if(APPLE)
    set(_libraries "${_output}/${target}.app/Contents/Frameworks")
  else()
    set(_libraries "${_output}")
  endif()
  if(NOT DEFINED APP_NATIVE_TARGETS AND NOT "NATIVE_TARGETS" IN_LIST APP_KEYWORDS_MISSING_VALUES)
    haxeon_add_native_packages(LIBRARY_DIRECTORY "${_libraries}")
    set(APP_NATIVE_TARGETS ${HAXEON_NATIVE_TARGETS})
  endif()
  if(APP_MODULE)
    # The SDK's entry points, which run the VM's haxeon_app_run (libhaxeon-app), as a release build's run its program.
    add_executable(${target} "${HAXEON_SDK_DIR}/src/haxeon_app.c")
    # Native libraries a module loads resolve the VM's API from the executable.
    set_target_properties(${target} PROPERTIES ENABLE_EXPORTS ON)
    # The whole VM: the module's natives are found by name in the executable, so nothing of it may be dropped.
    haxeon_link_whole_archive(${target} Haxeon::app)
  else()
    set(_exports)
    if(APP_NATIVE_TARGETS)
      set(_exports EXPORTS)
    endif()
    # The generated fragment sets it for an optimized-debug build.
    if(HAXEON_MODULE_OPTIMIZED_DEBUG)
      list(APPEND _exports OPTIMIZED_DEBUG)
    endif()
    # Beside the bundle, not in it, where code signing would take it for unsigned code.
    if(APPLE)
      list(APPEND _exports DSYM "${_output}/${target}.app.dSYM")
    endif()
    haxeon_add_c_executable(${target} SOURCES_DIR "${HAXEON_MODULE_C}" ${_exports})
  endif()
  # The SDK's libraries are built with the DLL C runtime, which the executable must link whatever its configuration.
  set_target_properties(${target} PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${_output}" C_STANDARD 11
    MSVC_RUNTIME_LIBRARY MultiThreadedDLL)
  # On Windows an app is a Windows program, in both modes: started from Explorer it opens no console window, and its entry
  # (wWinMain in haxeon_app.c) attaches a terminal's console when it has no output of its own. A runner that wants a console
  # program sets WIN32_EXECUTABLE OFF.
  if(WIN32)
    set_target_properties(${target} PROPERTIES WIN32_EXECUTABLE ON)
  endif()
  if(APPLE)
    set_target_properties(${target} PROPERTIES MACOSX_BUNDLE ON
      MACOSX_BUNDLE_BUNDLE_NAME "${HAXEON_APP_NAME}"
      MACOSX_BUNDLE_GUI_IDENTIFIER "${HAXEON_APP_ID}"
      MACOSX_BUNDLE_BUNDLE_VERSION "${HAXEON_APP_VERSION}"
      MACOSX_BUNDLE_SHORT_VERSION_STRING "${HAXEON_APP_VERSION}"
      BUILD_RPATH "@executable_path/../Frameworks" INSTALL_RPATH "@executable_path/../Frameworks")
    set(_module_directory "$<TARGET_BUNDLE_CONTENT_DIR:${target}>/Resources")
  else()
    if(UNIX)
      set_target_properties(${target} PROPERTIES BUILD_RPATH "\$ORIGIN" INSTALL_RPATH "\$ORIGIN")
    endif()
    set(_module_directory "$<TARGET_FILE_DIR:${target}>")
  endif()
  # The module where the executable looks for it, under its name, whenever the module changes; a program compiled ahead of
  # time is in the executable.
  set(_module_copy "${_module_directory}/$<TARGET_FILE_BASE_NAME:${target}>.hl")
  if(APP_MODULE)
    haxeon_copy_beside(${target} module "${APP_MODULE}" "${_module_copy}" "Copying the app's module for ${target}")
  else()
    add_custom_command(TARGET ${target} POST_BUILD COMMAND "${CMAKE_COMMAND}" -E rm -f "${_module_copy}" VERBATIM)
  endif()
  # The program's build id beside the program (the module the VM runs, or the executable a release build is), where
  # ProgramIdentity.current reads it.
  if(HAXEON_BUILD_ID)
    if(APP_MODULE)
      set(_program "${_module_copy}")
    else()
      set(_program "$<TARGET_FILE:${target}>")
    endif()
    haxeon_copy_beside(${target} build-id "${HAXEON_BUILD_ID}" "${_program}.build-id" "Copying the build id of ${target}")
  endif()
  # The native packages build before the app, their libraries in its directory (or its bundle's Frameworks).
  foreach(_native IN LISTS APP_NATIVE_TARGETS)
    if(NOT TARGET ${_native})
      message(FATAL_ERROR "haxeon_add_app(${target}): no native target ${_native}")
    endif()
    add_dependencies(${target} ${_native})
  endforeach()
endfunction()
