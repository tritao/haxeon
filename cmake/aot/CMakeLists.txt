# The executable of a program compiled ahead of time (`--target=hlc`, docs/design/AOT_BACKEND.md), from the C the compiler
# wrote, through the SDK's haxeon_add_c_executable: what `haxeon dev aot` and tests/aot build with.
#
#   cmake -S cmake/aot -B BUILD -G Ninja -DHaxeon_DIR=SDK/cmake -DC_SOURCES=OUTPUT.c -DOUTPUT=OUTPUT [-DDEVELOPMENT=ON] \
#     [-DEXPORTS=ON]
#   cmake --build BUILD
#
# makes OUTPUT (OUTPUT.exe and its OUTPUT.pdb on Windows with MSVC). The C compiler is CMake's choice: CC, or
# -DCMAKE_C_COMPILER, or a toolchain file for another target (MinGW). DEVELOPMENT is a development build's exact frames.
# EXPORTS makes a program find the VM in the executable for native libraries that ship beside it (haxeon_add_c_executable).
# The executable looks for the shared libraries it loads in its own directory first, where a console program's release
# build puts its native packages' libraries (`haxeon build --build-mode release`).
#
# STATIC_PACKAGES lists the native packages linked into the executable instead: for each `NAME|SOURCE|LIBRARY=TARGET`, SOURCE is
# its CMake project, added here with HAXEON_STATIC_LIBRARIES on, and TARGET the static library that stands in for the
# LIBRARY its bindings name. Only the functions the program may call are kept of it (natives.txt), and those a target's
# HAXEON_STATIC_SYMBOLS property is the pattern of, which something else finds by name.
cmake_minimum_required(VERSION 3.24)
project(aot_program C)

if(NOT C_SOURCES OR NOT OUTPUT)
  message(FATAL_ERROR "cmake/aot needs -DC_SOURCES=<directory --target=hlc wrote> and -DOUTPUT=<executable>")
endif()
find_package(Haxeon REQUIRED CONFIG)

# Before the flags below are cleared, which are the packages' own.
if(STATIC_PACKAGES)
  enable_language(CXX)
  set(HAXEON_STATIC_LIBRARIES ON)
  set(CMAKE_POSITION_INDEPENDENT_CODE ON)
  # So the program's link drops what it does not use of them (haxeon_add_c_executable).
  add_compile_options(-ffunction-sections -fdata-sections)
  foreach(_package IN LISTS STATIC_PACKAGES)
    string(REPLACE "|" ";" _package "${_package}")
    list(POP_FRONT _package _package_name _package_source)
    add_subdirectory("${_package_source}" "static/${_package_name}" EXCLUDE_FROM_ALL)
    list(APPEND _static_libraries ${_package})
  endforeach()
  set_property(DIRECTORY PROPERTY COMPILE_OPTIONS "")
endif()

# haxeon_add_c_executable chooses the optimization, so a configuration adds no C flags of its own: with MSVC, CMake's
# default configuration is Debug, whose /Od and /RTC1 the release build's /O2 cannot be combined with.
foreach(_config IN ITEMS DEBUG RELEASE RELWITHDEBINFO MINSIZEREL)
  set(CMAKE_C_FLAGS_${_config} "")
endforeach()

set(_options)
foreach(_option IN ITEMS DEVELOPMENT EXPORTS)
  if(${_option})
    list(APPEND _options ${_option})
  endif()
endforeach()
haxeon_add_c_executable(program SOURCES_DIR "${C_SOURCES}" ${_options})
foreach(_entry IN LISTS _static_libraries)
  string(REPLACE "=" ";" _entry "${_entry}")
  list(GET _entry 0 _library)
  list(GET _entry 1 _target)
  set(_symbols "${CMAKE_CURRENT_BINARY_DIR}/static/${_library}-symbols.c")
  get_filename_component(_script "${CMAKE_CURRENT_LIST_DIR}/../haxeon-static-symbols.cmake" ABSOLUTE)
  add_custom_command(OUTPUT "${_symbols}"
    COMMAND "${CMAKE_COMMAND}" "-DNM=${CMAKE_NM}" "-DARCHIVE=$<TARGET_FILE:${_target}>" "-DLIBRARY=${_library}"
      "-DNATIVES=${C_SOURCES}/natives.txt" "-DPATTERN=$<TARGET_PROPERTY:${_target},HAXEON_STATIC_SYMBOLS>"
      "-DOUTPUT=${_symbols}" "-DAPPLE=${APPLE}" -P "${_script}"
    DEPENDS ${_target} "$<TARGET_FILE:${_target}>" "${C_SOURCES}/natives.txt" "${_script}"
    COMMENT "Listing the functions of ${_target}"
    VERBATIM)
  target_sources(program PRIVATE "${_symbols}")
  target_link_libraries(program PRIVATE ${_target})
endforeach()
if(_static_libraries AND CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # The C++ runtime goes in too, where the toolchain has it as an archive, so that the program needs only the C library.
  include(CheckCXXSourceCompiles)
  set(CMAKE_REQUIRED_LINK_OPTIONS -static-libstdc++ -static-libgcc)
  check_cxx_source_compiles("#include <string>\nint main(int n, char **v) { return std::string(v[0]).size() == 0; }"
    HAXEON_STATIC_CXX_RUNTIME)
  unset(CMAKE_REQUIRED_LINK_OPTIONS)
  if(HAXEON_STATIC_CXX_RUNTIME)
    target_link_options(program PRIVATE -static-libstdc++ -static-libgcc)
    target_sources(program PRIVATE "${HAXEON_SDK_DIR}/src/hlc_cxx_terminate.cpp")
  endif()
endif()
get_filename_component(_output "${OUTPUT}" ABSOLUTE)
get_filename_component(_directory "${_output}" DIRECTORY)
get_filename_component(_name "${_output}" NAME)
set_target_properties(program PROPERTIES OUTPUT_NAME "${_name}" RUNTIME_OUTPUT_DIRECTORY "${_directory}")
# Windows searches the executable's directory itself.
if(APPLE)
  set_target_properties(program PROPERTIES BUILD_RPATH "@executable_path" INSTALL_RPATH "@executable_path")
elseif(UNIX)
  set_target_properties(program PROPERTIES BUILD_RPATH "\$ORIGIN" INSTALL_RPATH "\$ORIGIN")
endif()
