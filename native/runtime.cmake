# The Haxeon runtime's sources: every C file of native/runtime, each its own translation unit over runtime/runtime.h, and the
# directory watcher it binds. Dynamic C FFI (native/ffi) is listed separately so core runtime builds do not depend on libffi.
# Included by the root CMakeLists.txt and the Android build, so both compile the same files.
include("${CMAKE_CURRENT_LIST_DIR}/../cmake/haxeon-glob.cmake")
haxeon_glob(HAXEON_RUNTIME_SOURCES "${CMAKE_CURRENT_LIST_DIR}/runtime/*.c")
# A file named for an operating system (fs_posix.c, fs_win32.c) is built only there.
if(WIN32)
  list(FILTER HAXEON_RUNTIME_SOURCES EXCLUDE REGEX "_posix\\.c$")
else()
  list(FILTER HAXEON_RUNTIME_SOURCES EXCLUDE REGEX "_win32\\.c$")
endif()
list(SORT HAXEON_RUNTIME_SOURCES)
list(APPEND HAXEON_RUNTIME_SOURCES "${CMAKE_CURRENT_LIST_DIR}/watch/watch.c")

haxeon_glob(HAXEON_FFI_SOURCES "${CMAKE_CURRENT_LIST_DIR}/ffi/*.c")
list(SORT HAXEON_FFI_SOURCES)
