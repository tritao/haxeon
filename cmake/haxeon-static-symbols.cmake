# Writes the C file that makes a static library's functions reachable by name in the executable it is linked into, for
# native/runtime/static_library.c; those of a loaded library are found with dlsym (docs/design/AOT_BACKEND.md):
#
#   cmake -DNM=nm -DARCHIVE=libfoo.a -DLIBRARY=foo -DNATIVES=natives.txt -DPATTERN=^foo_ -DOUTPUT=foo-symbols.c
#     -P haxeon-static-symbols.cmake
#
# LIBRARY is the name the bindings give the library (`@library`). The file refers to each function it lists, so the linker takes
# them from the archive, and it lists only those the program may call: what NATIVES, the list the compiler writes
# (CNativeList), gives of LIBRARY, or every function when the program finds functions by names it has at run time. PATTERN
# names others to keep, which the program's text does not show. A function the archive lacks is not listed, and fails where it
# is called.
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
  if(NOT name MATCHES "^_+Z")
    list(APPEND names "${name}")
  endif()
endforeach()
file(STRINGS "${NATIVES}" facts)
if(NOT "open" IN_LIST facts)
  # The thunks of a C++ library record their exceptions here, which the runtime reads (native_cxx_last_error).
  set(used haxeon_cxx_thunk_last_error)
  set(prefix "c ${LIBRARY} ")
  string(LENGTH "${prefix}" length)
  foreach(fact IN LISTS facts)
    string(FIND "${fact}" "${prefix}" at)
    if(at EQUAL 0)
      string(SUBSTRING "${fact}" ${length} -1 name)
      list(APPEND used "${name}")
    endif()
  endforeach()
  set(linked "${names}")
  set(names "")
  foreach(name IN LISTS linked)
    if(name IN_LIST used OR (PATTERN AND name MATCHES "${PATTERN}"))
      list(APPEND names "${name}")
    endif()
  endforeach()
endif()
list(REMOVE_DUPLICATES names)
# In strcmp's order, which the lookup searches by.
list(SORT names COMPARE STRING CASE SENSITIVE)
list(LENGTH names count)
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
string(APPEND text "\t{ 0, 0 }\n};\nstatic haxeon_native_static_library library = { \"${LIBRARY}\", symbols, ${count}, 0 };\n
__attribute__((constructor)) static void register_library( void ) {
	haxeon_native_register_static(&library);
}
")
file(CONFIGURE OUTPUT "${OUTPUT}" CONTENT "@text@" @ONLY)
