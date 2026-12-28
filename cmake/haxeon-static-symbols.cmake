# Writes the C file that makes a static library's functions reachable by name in the executable it is linked into, for
# native/runtime/static_library.c; those of a loaded library are found with dlsym (docs/design/AOT_BACKEND.md):
#
#   cmake -DARCHIVE=libfoo.a -DLIBRARY=foo -DNATIVES=natives.txt -DPATTERN=^foo_ -DOUTPUT=foo-symbols.c [-DNM=nm]
#     -P haxeon-static-symbols.cmake
#
# LIBRARY is the name the bindings give the library (`@library`). The file refers to each function it lists, so the linker takes
# them from the archive, and it lists only those the program may call: what NATIVES, the list the compiler writes
# (CNativeList), gives of LIBRARY, or every function when the program finds functions by names it has at run time. PATTERN
# names others to keep, which the program's text does not show. A function the archive lacks is not listed, and fails where it
# is called. Its `haxeon_register_static_LIBRARY` makes the library known to the runtime.
#
# What the archive has is in its index, which GNU's ar and MSVC's lib write alike, so no toolchain's `nm` or `dumpbin` is
# needed. It has variables too, which are listed as functions only when every function is, and which nothing calls. A Mach-O
# archive's index is another; NM reads that one.
cmake_minimum_required(VERSION 3.24)
set(names "")
if(NM)
  execute_process(COMMAND "${NM}" -g "${ARCHIVE}" OUTPUT_VARIABLE listing ERROR_VARIABLE problem RESULT_VARIABLE status)
  if(NOT status EQUAL 0)
    message(FATAL_ERROR "Cannot list the functions of ${ARCHIVE} with ${NM}: ${problem}")
  endif()
  string(REGEX MATCHALL "[0-9a-fA-F]+ T [A-Za-z_][A-Za-z0-9_]*" lines "${listing}")
  foreach(line IN LISTS lines)
    # Mach-O names have an underscore before the C name.
    string(REGEX REPLACE "^[0-9a-fA-F]+ T _?" "" name "${line}")
    list(APPEND names "${name}")
  endforeach()
else()
  # "!<arch>\n", then the index as the first member: a header of 60 characters, with the name `/` first and the size at 48;
  # the number of symbols, big-endian; as many offsets of 4 bytes; and as many names, each ended by a NUL.
  file(READ "${ARCHIVE}" header LIMIT 68)
  if(NOT header MATCHES "^!<arch>\n/ ")
    message(FATAL_ERROR "${ARCHIVE} has no index of its functions")
  endif()
  string(SUBSTRING "${header}" 56 10 size)
  string(STRIP "${size}" size)
  file(READ "${ARCHIVE}" symbol_count OFFSET 68 LIMIT 4 HEX)
  math(EXPR first "68 + 4 + 4 * 0x${symbol_count}")
  math(EXPR length "68 + ${size} - ${first}")
  if(length GREATER 0)
    # CMake's strings hold no NUL, so the names are read as hexadecimal: a list of names, each byte with a space after it.
    file(READ "${ARCHIVE}" names OFFSET ${first} LIMIT ${length} HEX)
    string(REGEX REPLACE "(..)" "\\1 " names "${names}")
    string(REPLACE "00 " ";" names "${names}")
    foreach(range IN ITEMS "48;57" "65;90" "95;95" "97;122")
      list(GET range 0 low)
      list(GET range 1 high)
      foreach(code RANGE ${low} ${high})
        string(ASCII ${code} character)
        string(HEX "${character}" byte)
        string(REPLACE "${byte} " "${character}" names "${names}")
      endforeach()
    endforeach()
    # A name with another character, such as a C++ one of MSVC's, has a byte left as it was.
    list(FILTER names INCLUDE REGEX "^[A-Za-z_][A-Za-z0-9_]*$")
  endif()
endif()
list(FILTER names EXCLUDE REGEX "^_+Z")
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
string(MAKE_C_IDENTIFIER "haxeon_register_static_${LIBRARY}" register)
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

void ${register}( void ) {
	haxeon_native_register_static(&library);
}
")
file(CONFIGURE OUTPUT "${OUTPUT}" CONTENT "@text@" @ONLY)
