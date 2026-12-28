# The executables of the C backend's parity test (test-aot-programs.sh): every program of a run in one build, so the C compiler is
# probed and the SDK's package read once, not once per program. Each comes from the SDK's haxeon_add_c_executable, as an
# application's does; cmake/aot, which builds one program with its native packages, is what tests/aot/test-aot-compiler.sh covers.
#
#   cmake -S tests/aot -B BUILD -G Ninja -DHaxeon_DIR=SDK/cmake -DPROGRAMS=FILE [-DDEVELOPMENT=ON]
#
# PROGRAMS lists the programs, a line each: NAME|DIRECTORY, whose C is in DIRECTORY/NAME.c and whose executable is
# DIRECTORY/NAME. Its target is `program-NAME`, as a program may be named like a target CMake reserves (`test`).
cmake_minimum_required(VERSION 3.24)
project(aot_programs C)
find_package(Haxeon REQUIRED CONFIG)

# As cmake/aot does: haxeon_add_c_executable chooses the optimization.
foreach(_config IN ITEMS DEBUG RELEASE RELWITHDEBINFO MINSIZEREL)
  set(CMAKE_C_FLAGS_${_config} "")
endforeach()

set(_options)
if(DEVELOPMENT)
  set(_options DEVELOPMENT)
endif()

# As cmake/aot does: a program finds the shared libraries it loads in its own directory first; Windows searches it itself.
if(APPLE)
  set(CMAKE_BUILD_RPATH "@executable_path")
elseif(UNIX)
  set(CMAKE_BUILD_RPATH "\$ORIGIN")
endif()

set(_sdk_sources "/src/(haxeon_app|hlc_main|hlc_stack)\\.c$")

# The SDK's sources in every executable, compiled once with the options of the first program's, which are every program's.
function(aot_runtime_objects program)
  get_target_property(_sources ${program} SOURCES)
  list(FILTER _sources INCLUDE REGEX "${_sdk_sources}")
  add_library(aot-runtime OBJECT ${_sources})
  target_link_libraries(aot-runtime PRIVATE Haxeon::aot)
  foreach(_property IN ITEMS COMPILE_OPTIONS COMPILE_DEFINITIONS C_STANDARD C_EXTENSIONS MSVC_RUNTIME_LIBRARY)
    get_target_property(_value ${program} ${_property})
    if(_value)
      set_property(TARGET aot-runtime PROPERTY ${_property} "${_value}")
    endif()
  endforeach()
endfunction()

file(STRINGS "${PROGRAMS}" _programs)
foreach(_program IN LISTS _programs)
  string(REPLACE "|" ";" _program "${_program}")
  list(GET _program 0 _name)
  list(GET _program 1 _directory)
  set(_target "program-${_name}")
  haxeon_add_c_executable(${_target} SOURCES_DIR "${_directory}/${_name}.c" ${_options})
  if(NOT TARGET aot-runtime)
    aot_runtime_objects(${_target})
  endif()
  get_target_property(_sources ${_target} SOURCES)
  list(FILTER _sources EXCLUDE REGEX "${_sdk_sources}")
  set_target_properties(${_target} PROPERTIES SOURCES "${_sources};$<TARGET_OBJECTS:aot-runtime>"
    OUTPUT_NAME "${_name}" RUNTIME_OUTPUT_DIRECTORY "${_directory}")
endforeach()
