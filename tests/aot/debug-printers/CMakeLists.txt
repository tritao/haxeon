# The program of tests/integration/test-aot-debug-printers.sh, with the variables and types a debugger shows.
#
#   cmake -S tests/aot/debug-printers -B BUILD -DHaxeon_DIR=SDK/cmake -DSOURCES_DIR=DIR
cmake_minimum_required(VERSION 3.24)
project(aot_debug_printers C)
find_package(Haxeon REQUIRED CONFIG)

haxeon_add_c_executable(probe SOURCES_DIR "${SOURCES_DIR}" DEVELOPMENT)
# After the SDK's -g1, which keeps no variables.
target_compile_options(probe PRIVATE -g)
