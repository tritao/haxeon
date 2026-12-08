# Runs a command while holding the cross-process lock of a shared native CMake tree (see build/native/NativeCache):
#
#   cmake -DLOCK=<file> -DHOLDER=<text> [-DWAIT=<seconds>] [-DSTEP=<configure|build|publish|probe>]
#         [-DCACHE_FILE=<CMakeCache.txt> -DSOURCE=<dir> [-DSEED=<dir> -DSEED_MARK=<file>]] [-DEXPECT=<file>;...]
#         [-DPROBE_SOURCE=<dir> -DPROBE_BUILD=<dir> -DPROBE_CACHE=<file> -DPROBE_ENTRIES=<name=value;...> -DPROBE_MARK=<file>]
#         -P haxeon-locked.cmake -- <command> [<arguments>...]
#
# The `--` keeps CMake from acting on the command's own arguments: without it, a command `cmake ... -P <script>` would also
# have its script run by this CMake, after this one and outside the lock.
#
# The lock is an operating system file lock, so it is released when this process ends, however it ends; a killed build
# never blocks the next one. While the holder lives the wait has no fixed end (a cold build of a large package takes
# minutes): it reports every 30 s who holds the lock, and gives up after WAIT seconds (default 30 minutes) as a safety net.
# HOLDER is written beside the lock so a waiter can name who has it.
#
# Waiting: `file(LOCK ... TIMEOUT n)` retries once a second, so a waiter would notice a released lock up to a second late,
# at every hand-over. A waiter instead runs a child (this script with WAIT_ONLY) that blocks in the operating system until
# the lock is free, takes it and exits at once; the waiter then takes the lock itself. The child is stopped after 30 s, so
# the waiter can still report the holder and give up.
#
# Waiting outside the executor's slot (build/execution/Executor.runProcess): with HAXEON_LOCK_BUSY set to a file, a lock
# that another build holds is not waited for: that file is written and the script exits successfully at once, without
# running the command. The executor then runs the same command line with HAXEON_LOCK_WAIT_ONLY=1, which waits for the lock
# as above (reporting and giving up alike) and exits once it is free, and runs the step again in a slot.
#
# Coalescing: several builds started together (scripts/build.py runs four) each run the same configure and build of a
# shared tree, one after the other. A run that began after this build began read every source as this build would, so
# when such a run of the very same command finished successfully, this build has nothing left to do with the tree and
# skips the command. The executor sets HAXEON_BUILD_STARTED_MS to when its build began; without it nothing is skipped.
# The holder records when it began in a stamp named after the step and the command, beside the lock. Before it runs it
# removes the stamps of its step and of the steps after it (configure, then build, then publish), whatever their command,
# and it writes its own back only once the command succeeded. So a stamp always describes the last run of its step on the
# tree, made after everything before it: a failed or killed run leaves no stamp, and a configure with another command
# makes the next build run every step again. EXPECT lists files the command produces; a run is only skipped while they all
# exist.
#
# With CACHE_FILE and SOURCE, a CMake cache that another source directory generated is deleted once the lock is held,
# before the coalescing check, because CMake refuses to configure a tree for another source.
#
# Toolchain probe (build/native/NativeCache.toolchainProbe): every shared tree's first configure would detect the same MSVC
# compilers again (project() compiles and runs test programs, about a second per tree). With PROBE_SOURCE the command is the
# configure of a tiny C/C++ project, written here, that detects them once; PROBE_CACHE, the initial cache (`cmake -C`) the
# probe and the trees configure with, is written from PROBE_ENTRIES. PROBE_MARK records the probe's exit status and the
# CMake version that ran it ("0 3.31.6"). A failed probe only costs the time: its detection is discarded and the trees
# detect for themselves, and the build that lowers the probe next deletes a mark that records a failure or another CMake
# version, so the probe runs again (and warns again while it fails). With SEED (the probe's CMakeFiles), a tree configured
# for the first time gets the probe's detection results (CMakeFiles/<CMake version>/CMakeSystem.cmake and
# CMake<LANG>Compiler.cmake, which name no tree path) and CMAKE_PLATFORM_INFO_INITIALIZED, with which CMake loads them
# instead of detecting, as it does when it configures a tree again. That happens only when SEED_MARK records a successful
# probe by this very CMake version; a language the probe did not enable is detected as usual.
#
# SOURCE_DATE_EPOCH, which reproducible-build environments set, makes string(TIMESTAMP) return that fixed time instead of
# the clock: it is cleared while this script reads the clock and given back to the command.
if(WAIT_ONLY)
  # The waiter's child: returns as soon as the lock is free (taking it releases it again when this process ends).
  file(LOCK "${LOCK}" GUARD PROCESS RESULT_VARIABLE wait_locked)
  if(NOT wait_locked STREQUAL "0")
    message(FATAL_ERROR "Cannot lock ${LOCK}: ${wait_locked}")
  endif()
  return()
endif()

if(DEFINED FORGET_PROBE)
  # Runs under the probe's own lock so lowering never renames or deletes a mark while a probe writes or a configure seeds.
  get_filename_component(directory "${LOCK}" DIRECTORY)
  file(MAKE_DIRECTORY "${directory}")
  file(LOCK "${LOCK}" GUARD PROCESS TIMEOUT 5 RESULT_VARIABLE locked)
  if(locked STREQUAL "0" AND DEFINED PROBE_MARK AND EXISTS "${PROBE_MARK}")
    file(READ "${PROBE_MARK}" recorded)
    string(STRIP "${recorded}" recorded)
    set(keep FALSE)
    if(NOT FORGET_PROBE STREQUAL "" AND recorded STREQUAL "0 ${FORGET_PROBE}")
      set(keep TRUE)
    elseif(FORGET_PROBE STREQUAL "" AND recorded MATCHES "^0 ")
      set(keep TRUE)
    endif()
    if(NOT keep)
      file(REMOVE "${PROBE_MARK}")
    endif()
  endif()
  return()
endif()

if(NOT DEFINED WAIT)
  set(WAIT 1800)
endif()
if(NOT DEFINED STEP)
  set(STEP step)
endif()

set(had_source_date_epoch FALSE)
if(DEFINED ENV{SOURCE_DATE_EPOCH})
  set(had_source_date_epoch TRUE)
  set(source_date_epoch "$ENV{SOURCE_DATE_EPOCH}")
  unset(ENV{SOURCE_DATE_EPOCH})
endif()
# Meant for this script only, not for the command or the tools it starts.
set(busy_marker "$ENV{HAXEON_LOCK_BUSY}")
set(wait_only "$ENV{HAXEON_LOCK_WAIT_ONLY}")
unset(ENV{HAXEON_LOCK_BUSY})
unset(ENV{HAXEON_LOCK_WAIT_ONLY})

# Milliseconds since the epoch, in `out`.
function(haxeon_now_ms out)
  if(CMAKE_VERSION VERSION_GREATER_EQUAL 3.23)
    string(TIMESTAMP now "%s.%f" UTC)
    string(REGEX REPLACE "^([0-9]+)\\.([0-9][0-9][0-9]).*$" "\\1\\2" now "${now}")
  else()
    string(TIMESTAMP now "%s" UTC)
    set(now "${now}000")
  endif()
  set(${out} "${now}" PARENT_SCOPE)
endfunction()

# Writes `content` to `path` via a temp file in the same directory and atomic rename.
function(haxeon_write_atomic path content)
  get_filename_component(parent "${path}" DIRECTORY)
  file(MAKE_DIRECTORY "${parent}")
  string(RANDOM LENGTH 8 ALPHABET "0123456789abcdef" suffix)
  set(tmp "${path}.tmp-${suffix}")
  file(WRITE "${tmp}" "${content}")
  file(RENAME "${tmp}" "${path}")
endfunction()

# Seeds a fresh tree from the toolchain probe while holding the probe's own lock (`GUARD FUNCTION`) so concurrent probes
# or `FORGET_PROBE` calls never race with reading the mark or copying `CMake*Compiler.cmake`. Lock order: package -> probe.
function(haxeon_seed_tree seed seed_mark cache_file out_seeded)
  set(${out_seeded} FALSE PARENT_SCOPE)
  if(NOT DEFINED seed_mark OR seed_mark STREQUAL "")
    return()
  endif()
  get_filename_component(seed_root "${seed_mark}" DIRECTORY)
  set(seed_lock "${seed_root}.lock")
  get_filename_component(seed_lock_dir "${seed_lock}" DIRECTORY)
  if(NOT EXISTS "${seed_lock_dir}")
    return()
  endif()
  file(LOCK "${seed_lock}" GUARD FUNCTION TIMEOUT 30 RESULT_VARIABLE seed_locked)
  if(NOT seed_locked STREQUAL "0")
    return()
  endif()
  if(NOT EXISTS "${seed}/${CMAKE_VERSION}/CMakeSystem.cmake" OR NOT EXISTS "${seed_mark}")
    return()
  endif()
  file(READ "${seed_mark}" probed)
  string(STRIP "${probed}" probed)
  if(NOT probed STREQUAL "0 ${CMAKE_VERSION}")
    return()
  endif()
  get_filename_component(tree "${cache_file}" DIRECTORY)
  string(REGEX REPLACE "([][*?])" "[\\1]" seed_dir_pattern "${seed}/${CMAKE_VERSION}")
  file(GLOB detected LIST_DIRECTORIES false "${seed_dir_pattern}/CMakeSystem.cmake"
    "${seed_dir_pattern}/CMake*Compiler.cmake")
  file(MAKE_DIRECTORY "${tree}/CMakeFiles/${CMAKE_VERSION}")
  foreach(file IN LISTS detected)
    get_filename_component(name "${file}" NAME)
    if(NOT EXISTS "${tree}/CMakeFiles/${CMAKE_VERSION}/${name}")
      file(COPY_FILE "${file}" "${tree}/CMakeFiles/${CMAKE_VERSION}/${name}")
    endif()
  endforeach()
  set(${out_seeded} TRUE PARENT_SCOPE)
endfunction()

get_filename_component(directory "${LOCK}" DIRECTORY)
file(MAKE_DIRECTORY "${directory}")
file(LOCK "${LOCK}" GUARD PROCESS TIMEOUT 0 RESULT_VARIABLE locked)
if(NOT locked STREQUAL "0" AND NOT locked MATCHES "^[Tt]imeout")
  message(FATAL_ERROR "Cannot lock ${LOCK}: ${locked}")
endif()
if(NOT locked STREQUAL "0" AND NOT busy_marker STREQUAL "")
  file(WRITE "${busy_marker}" "${LOCK}\n")
  return()
endif()
if(NOT locked STREQUAL "0")
  string(TIMESTAMP wait_started "%s" UTC)
  set(waited 0)
  set(reported -1)
  while(NOT locked STREQUAL "0")
    if(waited GREATER_EQUAL WAIT OR waited GREATER_EQUAL reported)
      set(holder "unknown")
      if(EXISTS "${LOCK}.holder")
        file(READ "${LOCK}.holder" holder)
        string(STRIP "${holder}" holder)
      endif()
      if(waited GREATER_EQUAL WAIT)
        message(FATAL_ERROR "Gave up after ${waited} s waiting for the native build lock ${LOCK}, held by: ${holder}")
      endif()
      message(STATUS "haxeon: waiting ${waited} s for another build to finish with ${LOCK} (held by: ${holder})")
      math(EXPR reported "${waited} + 30")
    endif()
    execute_process(COMMAND "${CMAKE_COMMAND}" "-DLOCK=${LOCK}" -DWAIT_ONLY=1 -P "${CMAKE_CURRENT_LIST_FILE}"
      TIMEOUT 30 RESULT_VARIABLE wait_status OUTPUT_QUIET ERROR_VARIABLE wait_error)
    if(NOT wait_status STREQUAL "0" AND NOT wait_status MATCHES "[Tt]imeout")
      message(FATAL_ERROR "Failed waiting for the native build lock ${LOCK} (${wait_status}): ${wait_error}")
    endif()
    file(LOCK "${LOCK}" GUARD PROCESS TIMEOUT 0 RESULT_VARIABLE locked)
    if(NOT locked STREQUAL "0" AND NOT locked MATCHES "^[Tt]imeout")
      message(FATAL_ERROR "Cannot lock ${LOCK}: ${locked}")
    endif()
    string(TIMESTAMP now "%s" UTC)
    math(EXPR waited "${now} - ${wait_started}")
  endwhile()
endif()
if(wait_only)
  return()
endif()
file(WRITE "${LOCK}.holder" "${HOLDER}\n")

if(DEFINED PROBE_SOURCE)
  file(CONFIGURE OUTPUT "${PROBE_SOURCE}/CMakeLists.txt" CONTENT [=[
# Written by haxeon-locked.cmake: detects the native toolchain once for every shared CMake tree.
cmake_minimum_required(VERSION 3.19)
project(haxeon_toolchain_probe LANGUAGES C CXX)
]=])
  set(entries "# Written by haxeon-locked.cmake: the toolchain every shared CMake tree is configured with.\n")
  foreach(entry IN LISTS PROBE_ENTRIES)
    string(FIND "${entry}" "=" split)
    string(SUBSTRING "${entry}" 0 ${split} name)
    math(EXPR split "${split} + 1")
    string(SUBSTRING "${entry}" ${split} -1 value)
    string(APPEND entries "set(${name} [==[${value}]==] CACHE STRING \"\")\n")
  endforeach()
  set(write_probe_cache TRUE)
  if(EXISTS "${PROBE_CACHE}")
    file(READ "${PROBE_CACHE}" existing_cache)
    if(existing_cache STREQUAL entries)
      set(write_probe_cache FALSE)
    endif()
  endif()
  if(write_probe_cache)
    haxeon_write_atomic("${PROBE_CACHE}" "${entries}")
  endif()
endif()

# Everything after the script path (and the `--` after it) is the command. A semicolon inside an argument is escaped so the
# list keeps it whole.
set(command "")
set(seen FALSE)
set(skip FALSE)
math(EXPR last "${CMAKE_ARGC} - 1")
foreach(index RANGE 1 ${last})
  set(argument "${CMAKE_ARGV${index}}")
  if(seen)
    if(skip)
      set(skip FALSE)
    elseif(argument STREQUAL "--" AND command STREQUAL "")
    else()
      string(REPLACE ";" "\;" argument "${argument}")
      list(APPEND command "${argument}")
    endif()
  elseif(argument STREQUAL "-P")
    set(seen TRUE)
    set(skip TRUE)
  endif()
endforeach()

if(DEFINED CACHE_FILE AND DEFINED SOURCE AND EXISTS "${CACHE_FILE}")
  file(STRINGS "${CACHE_FILE}" line REGEX "^CMAKE_HOME_DIRECTORY:" LIMIT_COUNT 1)
  string(REGEX REPLACE "^[^=]*=" "" generated "${line}")
  file(REAL_PATH "${SOURCE}" wanted)
  if(EXISTS "${generated}")
    file(REAL_PATH "${generated}" generated)
  endif()
  if(WIN32)
    string(TOLOWER "${wanted}" wanted)
    string(TOLOWER "${generated}" generated)
  endif()
  if(NOT generated STREQUAL wanted)
    file(REMOVE "${CACHE_FILE}")
  endif()
endif()

string(SHA256 command_key "${command}")
string(SUBSTRING "${command_key}" 0 16 command_key)
set(stamp "${LOCK}.${STEP}.${command_key}.done")
set(build_started "$ENV{HAXEON_BUILD_STARTED_MS}")
if(build_started MATCHES "^[0-9]+$" AND EXISTS "${stamp}")
  file(READ "${stamp}" finished_run)
  string(STRIP "${finished_run}" finished_run)
  set(outputs_present TRUE)
  foreach(output IN LISTS EXPECT)
    if(NOT EXISTS "${output}")
      set(outputs_present FALSE)
    endif()
  endforeach()
  if(outputs_present AND finished_run MATCHES "^[0-9]+$" AND finished_run GREATER build_started)
    message(STATUS "haxeon: another build already ran this step on ${LOCK} after this build began; skipped")
    return()
  endif()
endif()

if(DEFINED SEED AND DEFINED CACHE_FILE AND NOT EXISTS "${CACHE_FILE}" AND CMAKE_VERSION VERSION_GREATER_EQUAL 3.21)
  haxeon_seed_tree("${SEED}" "${SEED_MARK}" "${CACHE_FILE}" tree_seeded)
  if(tree_seeded)
    list(APPEND command "-DCMAKE_PLATFORM_INFO_INITIALIZED:INTERNAL=1")
  endif()
endif()

# This run replaces whatever its step and the steps after it did to the tree before. Its own stamp goes by name. The
# others are found by listing the lock's directory and matching names as text: a glob over the path itself would read
# any [ ] * ? in it (a cache under "C:\src [work]") as a pattern and match nothing, leaving stale stamps behind.
set(cleared "${STEP}")
set(steps configure build publish)
list(FIND steps "${STEP}" position)
if(position GREATER -1)
  list(SUBLIST steps ${position} -1 cleared)
endif()
file(REMOVE "${stamp}")
get_filename_component(lock_name "${LOCK}" NAME)
# The directory as a glob pattern that matches only itself: each special character becomes a one-character class.
string(REGEX REPLACE "([][*?])" "[\\1]" directory_pattern "${directory}")
file(GLOB stamps LIST_DIRECTORIES false RELATIVE "${directory}" "${directory_pattern}/*.done")
foreach(name IN LISTS cleared)
  foreach(candidate IN LISTS stamps)
    string(FIND "${candidate}" "${lock_name}.${name}." at)
    if(at EQUAL 0)
      file(REMOVE "${directory}/${candidate}")
    endif()
  endforeach()
endforeach()
haxeon_now_ms(run_started)
if(DEFINED PROBE_SOURCE AND DEFINED PROBE_MARK)
  file(REMOVE "${PROBE_MARK}")
endif()
if(had_source_date_epoch)
  set(ENV{SOURCE_DATE_EPOCH} "${source_date_epoch}")
endif()
execute_process(COMMAND ${command} RESULT_VARIABLE status)
if(DEFINED PROBE_SOURCE)
  if(NOT status EQUAL 0)
    message(WARNING "haxeon: the toolchain probe failed (${status}); each native tree detects its compilers itself, and the next build probes again")
    file(REMOVE_RECURSE "${PROBE_BUILD}/CMakeFiles/${CMAKE_VERSION}")
  endif()
  haxeon_write_atomic("${PROBE_MARK}" "${status} ${CMAKE_VERSION}\n")
  if(NOT status EQUAL 0)
    return()
  endif()
endif()
if(NOT status EQUAL 0)
  message(FATAL_ERROR "${command} exited with ${status}")
endif()
file(WRITE "${stamp}" "${run_started}\n")
