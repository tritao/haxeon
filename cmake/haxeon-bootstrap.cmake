# Builds the compiler from this checkout's sources with the stage0 compiler, on the checkout's VM:
#   cmake -DHL=<hl> [-DSELF=ON] [-DSEED=<compiler.hl>] -P cmake/haxeon-bootstrap.cmake
#
# Without SELF, each build compiles the sources again until two in a row are identical, and that fixed point becomes
# bootstrap/compiler.hl, with its digest in bootstrap/stage0.txt. With SELF, one build must equal the compiler that made it,
# and nothing under bootstrap/ changes. SEED replaces the compiler cmake/haxeon-stage0.cmake resolves.
#
# scripts/bootstrap-compiler.sh and `haxeon dev bootstrap` (cli.dev.BuildMain) both run this. It needs only CMake and the VM, as
# the CLI may not exist yet, or not compile with a stage0 compiler that is too old. The caller puts the VM's libraries on the
# library path. The sources' manifest stays in out/bootstrap/compiler-sources.txt.
cmake_minimum_required(VERSION 3.24)

get_filename_component(repository "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
set(work "${repository}/out/bootstrap")
set(sources_file "${work}/compiler-sources.txt")
set(checked "${repository}/bootstrap/compiler.hl")
set(stage_limit 8)

if(NOT HL)
  message(FATAL_ERROR "usage: cmake -DHL=<hl> [-DSELF=ON] [-DSEED=<compiler.hl>] -P cmake/haxeon-bootstrap.cmake")
endif()

function(say text)
  execute_process(COMMAND "${CMAKE_COMMAND}" -E echo "${text}")
endfunction()

# Compiles the sources to `output` with `compiler`, or stops the script.
function(compile_with compiler output)
  set(before --build-mode=release --entry=compiler.driver.CompilerMain)
  set(after --root=src --root=stdlib --root=stdlib/compat "--sources-file=${sources_file}")
  say("[bootstrap] ${HL} ${compiler} -> ${output}")
  execute_process(
    COMMAND "${HL}" --gc-full-only "${compiler}" "--output=${output}" ${before} --compat=haxe ${after}
    WORKING_DIRECTORY "${repository}"
    RESULT_VARIABLE status
    ERROR_VARIABLE errors
    ECHO_ERROR_VARIABLE)
  # A stage0 compiler older than the option refuses it, and compiles these sources without it.
  if(NOT status EQUAL 0 AND errors MATCHES "Unknown compiler option \"--compat=haxe\"")
    execute_process(
      COMMAND "${HL}" --gc-full-only "${compiler}" "--output=${output}" ${before} ${after}
      WORKING_DIRECTORY "${repository}"
      RESULT_VARIABLE status)
  endif()
  if(NOT status EQUAL 0)
    message(FATAL_ERROR "HashLink compiler failed (${status}): ${compiler} -> ${output}")
  endif()
endfunction()

# Whether two compilers are the same bytes, and their function lists too. A downloaded stage0 compiler has no list to compare.
function(same_compiler left right result)
  file(SHA256 "${left}" left_digest)
  file(SHA256 "${right}" right_digest)
  if(left_digest STREQUAL right_digest AND EXISTS "${left}.functions")
    if(EXISTS "${right}.functions")
      file(SHA256 "${left}.functions" left_digest)
      file(SHA256 "${right}.functions" right_digest)
    else()
      set(right_digest "")
    endif()
  endif()
  if(left_digest STREQUAL right_digest)
    set(${result} TRUE PARENT_SCOPE)
  else()
    set(${result} FALSE PARENT_SCOPE)
  endif()
endfunction()

# Records the checked-in compiler in bootstrap/stage0.txt, keeping its `url=`.
function(write_pin)
  set(pin "${repository}/bootstrap/stage0.txt")
  file(SHA256 "${checked}" digest)
  set(url "")
  if(EXISTS "${pin}")
    file(STRINGS "${pin}" urls REGEX "^url=")
    if(urls)
      list(GET urls 0 url)
      string(REGEX REPLACE "^url=" "" url "${url}")
    endif()
  endif()
  set(commit "unknown")
  find_program(git_executable git)
  if(git_executable)
    execute_process(
      COMMAND "${git_executable}" -C "${repository}" rev-parse --short HEAD
      OUTPUT_VARIABLE revision
      OUTPUT_STRIP_TRAILING_WHITESPACE
      ERROR_QUIET
      RESULT_VARIABLE status)
    if(status EQUAL 0)
      set(commit "${revision}")
    endif()
  endif()
  file(CONFIGURE OUTPUT "${pin}" @ONLY NEWLINE_STYLE LF CONTENT
"# Pinned stage0 bootstrap compiler (ADR 0006).
# Refreshed by scripts/bootstrap-compiler.sh when updating bootstrap/compiler.hl.
# Set `url=` to a tagged release asset when removing bootstrap/compiler.hl from git.
sha256=@digest@
commit=@commit@
url=@url@
")
endfunction()

file(MAKE_DIRECTORY "${work}")

if(SEED)
  get_filename_component(seed "${SEED}" ABSOLUTE)
  if(NOT EXISTS "${seed}")
    message(FATAL_ERROR "missing stage0 compiler: ${seed}")
  endif()
else()
  set(STAGE0_OUT "${work}/stage0-path.txt")
  include("${CMAKE_CURRENT_LIST_DIR}/haxeon-stage0.cmake")
  get_filename_component(seed "${resolved}" ABSOLUTE)
endif()

# Relative paths in byte order, one a line: the order reaches the output.
file(GLOB_RECURSE sources RELATIVE "${repository}"
  "${repository}/src/*.hx" "${repository}/lib/*.hx" "${repository}/stdlib/*.hx")
list(SORT sources COMPARE STRING)
list(JOIN sources "\n" manifest)
file(CONFIGURE OUTPUT "${sources_file}" CONTENT "@manifest@\n" @ONLY NEWLINE_STYLE LF)

if(SELF)
  set(output "${work}/compiler-self.hl")
  compile_with("${seed}" "${output}")
  same_compiler("${seed}" "${output}" same)
  if(NOT same)
    message(FATAL_ERROR "Self-hosted compiler output differs from the stage0 compiler (${seed})")
  endif()
  say("PASS: checked-in compiler rebuilt itself identically")
  return()
endif()

set(current "${seed}")
foreach(stage RANGE 1 ${stage_limit})
  set(next "${work}/compiler-stage-${stage}.hl")
  compile_with("${current}" "${next}")
  same_compiler("${current}" "${next}" same)
  if(same)
    if(NOT current STREQUAL checked)
      file(COPY_FILE "${next}" "${checked}")
      file(COPY_FILE "${next}.functions" "${checked}.functions")
    endif()
    write_pin()
    say("PASS: bootstrap stages converged after ${stage} self-host stages")
    return()
  endif()
  set(current "${next}")
endforeach()
message(FATAL_ERROR "Bootstrap stages did not converge within ${stage_limit} stages")
