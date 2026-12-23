# The Haxeon runtime's sources: every C file of native/runtime, each its own translation unit over runtime/runtime.h, and the
# directory watcher it binds. Dynamic C FFI (native/ffi) is listed separately so core runtime builds do not depend on libffi.
# Included by the root CMakeLists.txt and the Android build, so both compile the same files.
include("${CMAKE_CURRENT_LIST_DIR}/../cmake/haxeon-glob.cmake")
haxeon_glob(HAXEON_RUNTIME_SOURCES "${CMAKE_CURRENT_LIST_DIR}/runtime/*.c")
list(SORT HAXEON_RUNTIME_SOURCES)
list(APPEND HAXEON_RUNTIME_SOURCES "${CMAKE_CURRENT_LIST_DIR}/watch/watch.c")

set(HAXEON_FFI_SOURCES "${CMAKE_CURRENT_LIST_DIR}/ffi/native_call.c")
