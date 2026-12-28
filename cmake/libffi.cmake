# Builds the pinned libffi (vendor/libffi) as a static library into install_dir.
#
# build_pinned_libffi, for Bootstrap.cmake on Linux and macOS, sets LIBFFI_INCLUDE_DIR and LIBFFI_LIBRARY in the
# caller's scope. On Windows the bootstrap builds none: the default (Release) preset compiles libffi in its own tree
# (cmake/libffi-msvc.cmake), and a Debug configure has build_pinned_libffi_msvc build the copy it links.

set(LIBFFI_MODULE_DIR "${CMAKE_CURRENT_LIST_DIR}")

function(libffi_run description working_dir)
  execute_process(
    COMMAND ${ARGN}
    WORKING_DIRECTORY "${working_dir}"
    RESULT_VARIABLE status
    COMMAND_ECHO STDOUT
  )
  if(NOT status EQUAL 0)
    message(FATAL_ERROR "${description} failed with exit code ${status}")
  endif()
endfunction()

# The standalone MSVC build of the pinned libffi (cmake/libffi) for one CRT, `config` Release (/MD) or Debug (/MDd),
# installed in install_dir/msvc-<config>, for Haxeon's CMakeLists.txt when a Debug or multi-config configure needs it. An
# install whose stamp names the same libffi revision, build script and MSVC toolset is kept. With `test`, the build's
# smoke test runs before it is installed.
function(build_pinned_libffi_msvc root_dir install_dir config test)
  set(submodule_dir "${root_dir}/vendor/libffi")
  if(NOT EXISTS "${submodule_dir}/configure.ac")
    message(FATAL_ERROR "pinned libffi submodule is missing; initialize vendor/libffi first")
  endif()
  string(TOLOWER "${config}" config_lower)
  file(MAKE_DIRECTORY "${root_dir}/out/libffi")
  # Serialize concurrent configures sharing the standalone libffi build and install trees.
  file(LOCK "${root_dir}/out/libffi/msvc-x64-static-${config_lower}.lock" GUARD FUNCTION)
  set(config_install_dir "${install_dir}/msvc-${config_lower}")
  find_program(GIT_EXECUTABLE git REQUIRED)
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" -c "safe.directory=${submodule_dir}" -C "${submodule_dir}" rev-parse HEAD
    OUTPUT_VARIABLE revision
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
  )
  set(script_hash "")
  foreach(script IN ITEMS libffi/CMakeLists.txt libffi/fficonfig.h libffi/PreprocessMasm.cmake libffi-msvc.cmake libffi-version.cmake)
    file(SHA256 "${LIBFFI_MODULE_DIR}/${script}" hash)
    string(APPEND script_hash "${hash}")
  endforeach()
  string(SHA256 script_hash "${script_hash}")
  set(stamp_file "${config_install_dir}/.build-stamp")
  set(stamp_value "${revision} ${config} ${script_hash} MSVC $ENV{VCToolsVersion}")
  if(EXISTS "${stamp_file}" AND EXISTS "${config_install_dir}/lib/ffi.lib")
    file(STRINGS "${stamp_file}" installed_stamp LIMIT_COUNT 1)
    if(installed_stamp STREQUAL stamp_value)
      message(STATUS "Pinned libffi ${config} ${revision} is already installed")
      return()
    endif()
  endif()
  # Use Ninja when the parent build uses it or ninja is available outside Visual Studio generators;
  # otherwise inherit the parent build's generator so VS generator builds do not require ninja.
  set(use_ninja FALSE)
  set(_libffi_make_program "")
  if(CMAKE_GENERATOR STREQUAL "Ninja")
    set(use_ninja TRUE)
    if(CMAKE_MAKE_PROGRAM)
      set(_libffi_make_program "${CMAKE_MAKE_PROGRAM}")
    endif()
  elseif(NOT CMAKE_GENERATOR MATCHES "^Visual Studio")
    find_program(_libffi_ninja ninja)
    if(_libffi_ninja)
      set(use_ninja TRUE)
      set(_libffi_make_program "${_libffi_ninja}")
    endif()
  endif()
  if(use_ninja)
    set(build_dir "${root_dir}/out/libffi/msvc-x64-static-${config_lower}")
    set(generator_args -G Ninja)
    if(_libffi_make_program)
      list(APPEND generator_args "-DCMAKE_MAKE_PROGRAM=${_libffi_make_program}")
    endif()
  else()
    string(MD5 _libffi_gen_md5 "${CMAKE_GENERATOR}|${CMAKE_GENERATOR_PLATFORM}|${CMAKE_GENERATOR_TOOLSET}")
    string(SUBSTRING "${_libffi_gen_md5}" 0 8 gen_hash)
    set(build_dir "${root_dir}/out/libffi/msvc-x64-static-${config_lower}-${gen_hash}")
    set(generator_args)
    if(CMAKE_GENERATOR)
      list(APPEND generator_args -G "${CMAKE_GENERATOR}")
    endif()
    if(CMAKE_GENERATOR_PLATFORM)
      list(APPEND generator_args -A "${CMAKE_GENERATOR_PLATFORM}")
    endif()
    if(CMAKE_GENERATOR_TOOLSET)
      list(APPEND generator_args -T "${CMAKE_GENERATOR_TOOLSET}")
    endif()
  endif()
  libffi_run("Configure pinned libffi ${config}" "${root_dir}"
    "${CMAKE_COMMAND}" -S "${LIBFFI_MODULE_DIR}/libffi" -B "${build_dir}"
    ${generator_args}
    "-DCMAKE_BUILD_TYPE=${config}"
    "-DCMAKE_INSTALL_PREFIX=${config_install_dir}")
  libffi_run("Build pinned libffi ${config}" "${root_dir}"
    "${CMAKE_COMMAND}" --build "${build_dir}" --config "${config}" --parallel)
  if(test)
    find_program(CTEST_EXECUTABLE ctest REQUIRED)
    libffi_run("Test pinned libffi ${config}" "${root_dir}"
      "${CTEST_EXECUTABLE}" --test-dir "${build_dir}" --output-on-failure -C "${config}")
  endif()
  libffi_run("Install pinned libffi ${config}" "${root_dir}"
    "${CMAKE_COMMAND}" --install "${build_dir}" --config "${config}")
  file(WRITE "${stamp_file}" "${stamp_value}\n")
endfunction()

function(build_pinned_libffi root_dir install_dir)
  set(submodule_dir "${root_dir}/vendor/libffi")
  if(NOT EXISTS "${submodule_dir}/configure.ac")
    message(FATAL_ERROR "pinned libffi submodule is missing; initialize vendor/libffi first")
  endif()


  find_program(GIT_EXECUTABLE git REQUIRED)
  set(git_safe "-c" "safe.directory=${root_dir}" "-c" "safe.directory=${submodule_dir}")
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" ${git_safe} -C "${submodule_dir}" rev-parse HEAD
    OUTPUT_VARIABLE revision
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
  )
  execute_process(
    COMMAND uname -m
    OUTPUT_VARIABLE host_arch
    OUTPUT_STRIP_TRAILING_WHITESPACE
  )
  set(source_dir "${root_dir}/out/libffi/source-${revision}")
  set(build_dir "${root_dir}/out/libffi/native-static")
  set(stamp_file "${install_dir}/.build-stamp")
  set(stamp_value "${revision} native-static ${CMAKE_HOST_SYSTEM_NAME}-${host_arch}")
  set(LIBFFI_INCLUDE_DIR "${install_dir}/include" PARENT_SCOPE)
  set(LIBFFI_LIBRARY "${install_dir}/lib/libffi.a" PARENT_SCOPE)

  if(EXISTS "${stamp_file}" AND EXISTS "${install_dir}/include/ffi.h" AND EXISTS "${install_dir}/lib/libffi.a")
    file(STRINGS "${stamp_file}" installed_stamp LIMIT_COUNT 1)
    if(installed_stamp STREQUAL stamp_value)
      message(STATUS "Pinned libffi ${revision} is already installed")
      return()
    endif()
  endif()

  foreach(tool IN ITEMS autoreconf make tar)
    find_program(libffi_tool_${tool} "${tool}")
    if(NOT libffi_tool_${tool})
      message(FATAL_ERROR "missing required libffi build tool: ${tool}")
    endif()
  endforeach()

  if(NOT EXISTS "${source_dir}/configure.ac")
    file(MAKE_DIRECTORY "${source_dir}")
    execute_process(
      COMMAND "${GIT_EXECUTABLE}" ${git_safe} -C "${submodule_dir}" archive HEAD
      COMMAND tar -x -C "${source_dir}"
      COMMAND_ERROR_IS_FATAL ANY
    )
  endif()
  # libffi's configure.ac calls a Libtool macro that newer libtoolize installs no longer ship.
  file(COPY_FILE "${LIBFFI_MODULE_DIR}/libffi-libtool-compat.m4" "${source_dir}/m4/libtool-compat.m4")
  file(READ "${source_dir}/acinclude.m4" acinclude)
  if(NOT acinclude MATCHES "m4/libtool-compat\\.m4")
    file(APPEND "${source_dir}/acinclude.m4" "\nm4_include([m4/libtool-compat.m4])\n")
  endif()
  libffi_run("Regenerate libffi configure" "${source_dir}" autoreconf -f -v -i)

  # A rebuild starts clean: a build tree configured for other sources keeps their paths in its dependencies.
  file(REMOVE_RECURSE "${build_dir}")
  file(MAKE_DIRECTORY "${build_dir}" "${install_dir}")
  libffi_run("Configure pinned libffi" "${build_dir}"
    "${source_dir}/configure" "--prefix=${install_dir}"
    --enable-static --disable-shared --with-pic --disable-docs)

  set(jobs "$ENV{BUILD_JOBS}")
  if(NOT jobs MATCHES "^[1-9][0-9]*$")
    cmake_host_system_information(RESULT jobs QUERY NUMBER_OF_LOGICAL_CORES)
  endif()
  libffi_run("Build pinned libffi" "${build_dir}" make "-j${jobs}")
  libffi_run("Install pinned libffi" "${build_dir}" make install)

  file(WRITE "${stamp_file}" "${stamp_value}\n")
  message(STATUS "Built pinned libffi ${revision} into ${install_dir}")
endfunction()
