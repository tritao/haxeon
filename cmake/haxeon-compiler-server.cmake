# The compiler worker's bytecode that the native build compiles beside the VM (HAXEON_PREBUILT_WORKER in CMakeLists.txt):
# its compile arguments, its stamp, and its publication.
#
# Included (CMakeLists.txt), it only sets HAXEON_COMPILER_PACKAGES and HAXEON_WORKER_ARGUMENTS: the arguments the self-hosted compiler builds the worker
# with, as build.CompilerSources.selfHostedFlags gives them for cli.CompilerServer, before --sources-file and
# --output. As a script it runs one step of the rule:
#
#   cmake -DMODE=warm -DLIST=<file of paths> -DDONE=<file> -P <this>
#   cmake -DMODE=snapshot -DCHECKOUT=<checkout> -DCOMPILER=<compiler.hl> -DSNAPSHOT=<file> [-DEXTRA=<file>] -P <this>
#   cmake -DMODE=stamp -DCHECKOUT=<checkout> -DCOMPILER=<compiler.hl> -DSTAMP=<file> -P <this>
#   cmake -DMODE=publish -DCHECKOUT=<checkout> -DCOMPILER=<compiler.hl> -DSNAPSHOT=<file> [-DEXTRA=<file>] -DSTAMP=<file>
#     -DFROM=<built> -DTO=<published> -P <this>
#
# The stamp is what build.CompilerSources.workerStamp computes and prebuiltWorker compares before the CLI copies the
# bytecode instead of compiling the worker: the digest of the compiler's sources and standard library, as
# build.AotCompiler.sourcesDigest computes it, the digest of the self-hosted compiler, and the compile arguments.
#
# The prebuilt worker must be built from the sources its stamp describes. Reading every source to digest it costs
# seconds on a fresh checkout on Windows, where the virus scanner checks each file on its first read, so the digest is
# not taken before the compile but beside it:
#   - `snapshot` records the path, size and modification time (to the microsecond) of every file the stamp covers, which
#     reads no file;
#   - the compile and `stamp` run after it, side by side;
#   - `publish` takes the snapshot again and publishes the bytecode with the stamp only when it is unchanged: then no file
#     changed between the snapshot and the end of the compile, so the stamp describes what the compile read. Else it
#     publishes nothing and the CLI builds the worker from the sources as before.
# `warm` only reads the files LIST names, so that the first read of each, which the virus scanner checks for several
# milliseconds on a fresh checkout, happens in several processes at once (CMakeLists.txt runs eight) at the start of the
# native build, instead of one file at a time in the stamp and in each compile. It takes no part in what is published.
# The old stamp is removed first and the new one written last, so no moment pairs a stamp with bytecode it does not
# describe.

set(HAXEON_WORKER_ARGUMENTS --build-mode=release --compat=haxe --entry=cli.CompilerServer --root=src --root=stdlib)
if(DEFINED CHECKOUT)
  if(EXISTS "${CHECKOUT}/stdlib/compat")
    list(APPEND HAXEON_WORKER_ARGUMENTS --root=stdlib/compat)
  endif()
  if(EXISTS "${CHECKOUT}/lib/portable")
    list(APPEND HAXEON_WORKER_ARGUMENTS --root=lib/portable)
  endif()
else()
  if(EXISTS "${CMAKE_CURRENT_LIST_DIR}/../stdlib/compat")
    list(APPEND HAXEON_WORKER_ARGUMENTS --root=stdlib/compat)
  endif()
  if(EXISTS "${CMAKE_CURRENT_LIST_DIR}/../lib/portable")
    list(APPEND HAXEON_WORKER_ARGUMENTS --root=lib/portable)
  endif()
endif()
# The packages the command line and the language server use, as `<package>=<source directory>`: build.CompilerSources.PACKAGES.
set(HAXEON_COMPILER_PACKAGES std.document=packages/document/src std.expression=packages/expression/src
  std.schema=packages/schema/src)
if(NOT CMAKE_SCRIPT_MODE_FILE)
  return()
endif()

if(MODE STREQUAL "warm")
  file(STRINGS "${LIST}" paths)
  foreach(path IN LISTS paths)
    if(EXISTS "${path}")
      file(SHA256 "${path}" ignored)
    endif()
  endforeach()
  file(TOUCH "${DONE}")
  return()
endif()

if(NOT DEFINED MODE OR NOT DEFINED CHECKOUT OR NOT DEFINED COMPILER)
  message(FATAL_ERROR "usage: cmake -DMODE=snapshot|stamp|publish -DCHECKOUT=<dir> -DCOMPILER=<file> [-DSNAPSHOT=<file>] "
    "[-DSTAMP=<file>] [-DFROM=<file> -DTO=<file>] -P haxeon-compiler-server.cmake")
endif()

# The roots are build.CompilerSources.roots (src, then lib/portable when it exists), the packages that exist
# (build.CompilerSources.packageRoots) and the SDK's standard library, which a checkout's SDK takes from the checkout.
set(roots "${CHECKOUT}/src")
if(EXISTS "${CHECKOUT}/lib/portable")
  list(APPEND roots "${CHECKOUT}/lib/portable")
endif()
foreach(package IN LISTS HAXEON_COMPILER_PACKAGES)
  string(REGEX REPLACE "^[^=]*=" "" package_source "${package}")
  if(EXISTS "${CHECKOUT}/${package_source}")
    list(APPEND roots "${CHECKOUT}/${package_source}")
  endif()
endforeach()
list(APPEND roots "${CHECKOUT}/stdlib")

# Lists every entry of `directory` (including POSIX dotfiles, excluding `.` and `..`), escaping glob metacharacters
# (`[ ] * ?`) in `directory` so paths containing brackets match identically to `AotCompiler.sourcesDigest`.
function(haxeon_list_entries directory out)
  string(REGEX REPLACE "([][*?])" "[\\1]" directory_pattern "${directory}")
  file(GLOB found LIST_DIRECTORIES true RELATIVE "${directory}" "${directory_pattern}/*" "${directory_pattern}/.*")
  if(found)
    list(REMOVE_ITEM found "." "..")
  endif()
  if(found)
    list(REMOVE_DUPLICATES found)
    list(SORT found)
  endif()
  set(${out} "${found}" PARENT_SCOPE)
endfunction()

# Every file below `root`/`relative`, depth first with each directory's entries in byte order, as `<path> <sha256>` lines
# appended to `text` in the caller's scope (build.AotCompiler.sourcesDigest).
function(haxeon_digest_tree root relative)
  if(relative STREQUAL "")
    set(directory "${root}")
  else()
    set(directory "${root}/${relative}")
  endif()
  haxeon_list_entries("${directory}" entries)
  foreach(entry IN LISTS entries)
    if(relative STREQUAL "")
      set(child "${entry}")
    else()
      set(child "${relative}/${entry}")
    endif()
    if(IS_DIRECTORY "${root}/${child}")
      haxeon_digest_tree("${root}" "${child}")
    else()
      file(SHA256 "${root}/${child}" digest)
      string(APPEND text "${child} ${digest}\n")
    endif()
  endforeach()
  set(text "${text}" PARENT_SCOPE)
endfunction()

# Collects every file below `root`/`relative` into `files` in the caller's scope, matching `haxeon_digest_tree`.
function(haxeon_collect_files root relative)
  if(relative STREQUAL "")
    set(directory "${root}")
  else()
    set(directory "${root}/${relative}")
  endif()
  haxeon_list_entries("${directory}" entries)
  foreach(entry IN LISTS entries)
    if(relative STREQUAL "")
      set(child "${entry}")
    else()
      set(child "${relative}/${entry}")
    endif()
    if(IS_DIRECTORY "${root}/${child}")
      haxeon_collect_files("${root}" "${child}")
    else()
      list(APPEND files "${root}/${child}")
    endif()
  endforeach()
  set(files "${files}" PARENT_SCOPE)
endfunction()

# The stamp's text.
function(haxeon_worker_stamp out)
  set(text "format 1\n")
  set(index 0)
  foreach(root IN LISTS roots)
    string(APPEND text "root ${index}\n")
    haxeon_digest_tree("${root}" "")
    math(EXPR index "${index} + 1")
  endforeach()
  string(SHA256 sources "${text}")
  file(SHA256 "${COMPILER}" builder)
  list(JOIN HAXEON_WORKER_ARGUMENTS " " arguments)
  set(${out} "sources ${sources}\nbuilder ${builder}\narguments ${arguments}\n" PARENT_SCOPE)
endfunction()

# Size and modification time of every file the stamp covers, the compiler and EXTRA (the sources list the compile reads).
function(haxeon_worker_snapshot out)
  set(files)
  foreach(root IN LISTS roots)
    haxeon_collect_files("${root}" "")
  endforeach()
  list(SORT files)
  list(APPEND files "${COMPILER}")
  if(DEFINED EXTRA)
    list(APPEND files "${EXTRA}")
  endif()
  set(text "")
  foreach(path IN LISTS files)
    if(EXISTS "${path}")
      file(SIZE "${path}" size)
      file(TIMESTAMP "${path}" modified "%s.%f" UTC)
      string(APPEND text "${path} ${size} ${modified}\n")
    else()
      string(APPEND text "${path} missing\n")
    endif()
  endforeach()
  set(${out} "${text}" PARENT_SCOPE)
endfunction()

# With LF line ends, which file(WRITE) turns into CRLF on Windows. Only @VAR@ is substituted, which no path or digest has.
function(haxeon_write path content)
  file(CONFIGURE OUTPUT "${path}" CONTENT "${content}" @ONLY NEWLINE_STYLE UNIX)
endfunction()

if(MODE STREQUAL "snapshot")
  haxeon_worker_snapshot(current)
  haxeon_write("${SNAPSHOT}" "${current}")
elseif(MODE STREQUAL "stamp")
  haxeon_worker_stamp(current)
  haxeon_write("${STAMP}" "${current}")
elseif(MODE STREQUAL "publish")
  if(NOT DEFINED FROM OR NOT DEFINED TO OR NOT DEFINED SNAPSHOT OR NOT DEFINED STAMP)
    message(FATAL_ERROR "publish needs -DSNAPSHOT, -DSTAMP, -DFROM=<built bytecode> and -DTO=<published bytecode>")
  endif()
  file(REMOVE "${TO}.sources")
  haxeon_worker_snapshot(current)
  file(READ "${SNAPSHOT}" before)
  if(NOT before STREQUAL current)
    message(WARNING "The compiler's sources changed while the worker compiled; the CLI builds it when it needs it")
    return()
  endif()
  file(READ "${STAMP}" stamp)
  include("${CMAKE_CURRENT_LIST_DIR}/haxeon-replace.cmake")
  haxeon_write("${TO}.sources" "${stamp}")
else()
  message(FATAL_ERROR "Unknown MODE ${MODE}")
endif()
