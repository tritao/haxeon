# Writes the C file that makes a static library's functions reachable by name in the executable it is linked into, for
# native/runtime/static_library.c; those of a loaded library are found with dlsym (docs/design/AOT_BACKEND.md):
#
#   cmake -DNM=nm -DARCHIVE=libfoo.a -DLIBRARY=foo -DPATTERN=^foo_ -DOUTPUT=foo-symbols.c -P haxeon-static-symbols.cmake
#
# LIBRARY is the name the bindings give the library (`@library`), and PATTERN which of its C functions they may call; without
# one, all of them. The file refers to each function it lists, so the linker takes them from the archive.
cmake_policy(SET CMP0057 NEW)
execute_process(COMMAND "${NM}" -g "${ARCHIVE}" OUTPUT_VARIABLE listing ERROR_VARIABLE problem RESULT_VARIABLE status)
if(NOT status EQUAL 0)
  message(FATAL_ERROR "Cannot list the functions of ${ARCHIVE} with ${NM}: ${problem}")
endif()
string(REGEX MATCHALL "[0-9a-fA-F]+ T [A-Za-z_][A-Za-z0-9_]*" lines "${listing}")
set(names "")
foreach(line IN LISTS lines)
  string(REGEX REPLACE "^[0-9a-fA-F]+ T " "" name "${line}")
  if(APPLE)
    # Mach-O names have an underscore before the C name.
    string(REGEX REPLACE "^_" "" name "${name}")
  endif()
  if(NOT name MATCHES "^_+Z" AND (NOT PATTERN OR name MATCHES "${PATTERN}"))
    list(APPEND names "${name}")
  endif()
endforeach()
list(REMOVE_DUPLICATES names)
# In strcmp's order, which the lookup searches by.
list(SORT names COMPARE STRING CASE SENSITIVE)
list(LENGTH names count)
if(count EQUAL 0)
  message(FATAL_ERROR "${ARCHIVE} has no function that matches \"${PATTERN}\"")
endif()
set(text "/* The functions of ${LIBRARY}, linked into this program (cmake/haxeon-static-symbols.cmake). */
/* As native/runtime/static_library.h declares them. */
typedef struct { const char *name; void *address; } haxeon_native_static_symbol;
typedef struct haxeon_native_static_library {
	const char *name;
	const haxeon_native_static_symbol *symbols;
	int count;
	struct haxeon_native_static_library *next;
} haxeon_native_static_library;
extern void haxeon_native_register_static( haxeon_native_static_library *library );

")
foreach(name IN LISTS names)
  string(APPEND text "extern void ${name}( void );\n")
endforeach()
string(APPEND text "\nstatic const haxeon_native_static_symbol symbols[] = {\n")
foreach(name IN LISTS names)
  string(APPEND text "\t{ \"${name}\", (void *)${name} },\n")
endforeach()
string(APPEND text "};\nstatic haxeon_native_static_library library = { \"${LIBRARY}\", symbols, ${count}, 0 };\n
__attribute__((constructor)) static void register_library( void ) {
	haxeon_native_register_static(&library);
}
")
file(CONFIGURE OUTPUT "${OUTPUT}" CONTENT "@text@" @ONLY)
