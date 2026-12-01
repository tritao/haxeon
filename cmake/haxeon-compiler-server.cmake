# The stamp of the compiler worker's bytecode that the native build compiles beside the VM (HAXEON_SELF_HOSTED_CLI in
# CMakeLists.txt), and its publication:
#
#   cmake -DMODE=stamp -DCHECKOUT=<checkout> -DCOMPILER=<compiler.hl> -DSTAMP=<file> -P cmake/haxeon-compiler-server.cmake
#   cmake -DMODE=publish -DCHECKOUT=<checkout> -DCOMPILER=<compiler.hl> -DSTAMP=<file> -DFROM=<built> -DTO=<published>
#     -P cmake/haxeon-compiler-server.cmake
#
# The stamp is what build.CompilerSources.prebuiltWorker compares before the CLI copies the bytecode instead of compiling
# the worker: the digest of the compiler's sources and standard library, as build.AotCompiler.sourcesDigest computes it,
# and the digest of the self-hosted compiler. `stamp` writes it before the compile. `publish` computes it again after the
# compile and publishes the bytecode with it only when nothing changed meanwhile; else it publishes nothing and the CLI
# builds the worker from the sources as before. The old stamp is removed first and the new one written last, so no moment
# pairs a stamp with bytecode it does not describe.
if(NOT DEFINED MODE OR NOT DEFINED CHECKOUT OR NOT DEFINED COMPILER OR NOT DEFINED STAMP)
  message(FATAL_ERROR "usage: cmake -DMODE=stamp|publish -DCHECKOUT=<dir> -DCOMPILER=<file> -DSTAMP=<file> "
    "[-DFROM=<file> -DTO=<file>] -P haxeon-compiler-server.cmake")
endif()

# Every file below `root`/`relative`, depth first with each directory's entries in byte order, as `<path> <sha256>` lines
# (build.AotCompiler.digestTree).
function(haxeon_digest_tree root relative out)
  if(relative STREQUAL "")
    set(directory "${root}")
  else()
    set(directory "${root}/${relative}")
  endif()
  file(GLOB entries LIST_DIRECTORIES true RELATIVE "${directory}" "${directory}/*")
  list(SORT entries)
  set(text "")
  foreach(entry IN LISTS entries)
    if(relative STREQUAL "")
      set(child "${entry}")
    else()
      set(child "${relative}/${entry}")
    endif()
    if(IS_DIRECTORY "${root}/${child}")
      haxeon_digest_tree("${root}" "${child}" nested)
      string(APPEND text "${nested}")
    else()
      file(SHA256 "${root}/${child}" digest)
      string(APPEND text "${child} ${digest}\n")
    endif()
  endforeach()
  set(${out} "${text}" PARENT_SCOPE)
endfunction()

# The stamp's text. The roots are build.CompilerSources.roots (src, then lib/haxeon-io when it exists) and the SDK's
# standard library, which a checkout's SDK takes from the checkout.
function(haxeon_worker_stamp out)
  set(roots "${CHECKOUT}/src")
  if(EXISTS "${CHECKOUT}/lib/haxeon-io")
    list(APPEND roots "${CHECKOUT}/lib/haxeon-io")
  endif()
  list(APPEND roots "${CHECKOUT}/stdlib")
  set(text "format 1\n")
  set(index 0)
  foreach(root IN LISTS roots)
    haxeon_digest_tree("${root}" "" tree)
    string(APPEND text "root ${index}\n${tree}")
    math(EXPR index "${index} + 1")
  endforeach()
  string(SHA256 sources "${text}")
  file(SHA256 "${COMPILER}" builder)
  set(${out} "sources ${sources}\nbuilder ${builder}\n" PARENT_SCOPE)
endfunction()

# With LF line ends, which file(WRITE) turns into CRLF on Windows.
function(haxeon_write_stamp path)
  file(CONFIGURE OUTPUT "${path}" CONTENT "${current}" NEWLINE_STYLE UNIX)
endfunction()

haxeon_worker_stamp(current)
if(MODE STREQUAL "stamp")
  haxeon_write_stamp("${STAMP}")
elseif(MODE STREQUAL "publish")
  if(NOT DEFINED FROM OR NOT DEFINED TO)
    message(FATAL_ERROR "publish needs -DFROM=<built bytecode> -DTO=<published bytecode>")
  endif()
  file(REMOVE "${TO}.sources")
  file(READ "${STAMP}" before)
  if(NOT before STREQUAL current)
    message(WARNING "The compiler's sources changed while the worker compiled; the CLI builds it when it needs it")
    return()
  endif()
  include("${CMAKE_CURRENT_LIST_DIR}/haxeon-replace.cmake")
  haxeon_write_stamp("${TO}.sources")
else()
  message(FATAL_ERROR "Unknown MODE ${MODE}")
endif()
