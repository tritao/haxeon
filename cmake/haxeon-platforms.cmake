set(_android_stage "${HAXEON_SDK_DIR}/platforms/android")
set(_web_stage "${HAXEON_SDK_DIR}/platforms/web")
set(_platform_files)
haxeon_stage(_platform_files "${_android_stage}" "${CMAKE_SOURCE_DIR}/native/android/versions.txt")
haxeon_stage(_platform_files "${_web_stage}" "${CMAKE_SOURCE_DIR}/stdlib/runtime/wasm/haxeon-host.js")
add_custom_target(haxeon-platforms DEPENDS ${_platform_files})
add_dependencies(haxeon-sdk haxeon-platforms)

set(_android_sdk "$ENV{ANDROID_HOME}")
if(NOT _android_sdk)
  set(_android_sdk "$ENV{ANDROID_SDK_ROOT}")
endif()
if(NOT _android_sdk)
  set(_android_sdk "${CMAKE_SOURCE_DIR}/.tools/android-sdk")
endif()
# The Android host library needs the whole pinned toolchain (cmake/haxeon-android-toolchain.cmake installs it): an SDK
# with some other CMake or build tools, as CI runners have, would fail Gradle's checks. AUTO builds it when the toolchain
# is there and says what is missing otherwise; ON (release builds) makes a missing piece an error; OFF never builds it.
set(HAXEON_ANDROID AUTO CACHE STRING "Build the Android host library: AUTO, ON or OFF")
set_property(CACHE HAXEON_ANDROID PROPERTY STRINGS AUTO ON OFF)
file(STRINGS "${CMAKE_SOURCE_DIR}/native/android/versions.txt" _android_pins)
foreach(_pin IN LISTS _android_pins)
  if(_pin MATCHES "^([a-z-]+)=(.+)$")
    string(REPLACE "-" "_" _key "${CMAKE_MATCH_1}")
    set(_android_${_key} "${CMAKE_MATCH_2}")
  endif()
endforeach()
find_package(Java QUIET COMPONENTS Runtime)
set(_android_missing "")
if(NOT Java_FOUND)
  list(APPEND _android_missing "a Java runtime")
endif()
foreach(_path "ndk/${_android_ndk}/source.properties" "cmake/${_android_cmake}/bin/cmake"
    "build-tools/${_android_build_tools}" "platforms/android-${_android_platform}")
  if(NOT EXISTS "${_android_sdk}/${_path}")
    list(APPEND _android_missing "${_android_sdk}/${_path}")
  endif()
endforeach()
list(JOIN _android_missing ", " _android_missing_text)
if(HAXEON_ANDROID STREQUAL "OFF")
elseif(_android_missing AND HAXEON_ANDROID STREQUAL "ON")
  message(FATAL_ERROR "HAXEON_ANDROID=ON, but the pinned Android toolchain is incomplete: missing "
    "${_android_missing_text}. Install it with: cmake -P cmake/haxeon-android-toolchain.cmake")
elseif(_android_missing)
  message(STATUS "Android host library skipped: missing ${_android_missing_text} "
    "(cmake -P cmake/haxeon-android-toolchain.cmake installs it)")
else()
  # Gradle takes seconds to find that nothing changed, so it runs only when an input of the library did: the Gradle project, less
  # what it builds in its own directory, and what cpp/CMakeLists.txt compiles and includes.
  set(_android_project "${CMAKE_SOURCE_DIR}/native/android")
  haxeon_glob(_android_inputs "${_android_project}/*.gradle" "${_android_project}/*.xml" "${_android_project}/versions.txt")
  haxeon_glob(_android_sources RECURSE "${_android_project}/cpp/*" "${_android_project}/java/*" "${CMAKE_SOURCE_DIR}/native/app/*"
    "${CMAKE_SOURCE_DIR}/native/ffi/*" "${CMAKE_SOURCE_DIR}/native/runtime/*" "${CMAKE_SOURCE_DIR}/native/shared/*"
    "${CMAKE_SOURCE_DIR}/native/watch/*" "${CMAKE_SOURCE_DIR}/vendor/blake3/*" "${CMAKE_SOURCE_DIR}/vendor/hashlink/src/*"
    "${CMAKE_SOURCE_DIR}/vendor/hashlink/include/lz4/*" "${CMAKE_SOURCE_DIR}/vendor/hashlink/include/pcre/*"
    "${CMAKE_SOURCE_DIR}/vendor/hashlink/include/rapidhash/*" "${CMAKE_SOURCE_DIR}/vendor/libffi/include/*"
    "${CMAKE_SOURCE_DIR}/vendor/libffi/src/*")
  set(_android_wrapper "${CMAKE_SOURCE_DIR}/templates/app/android/gradle/wrapper/gradle-wrapper")
  set(_android_host "${_android_stage}/haxeon-host.aar")
  add_custom_command(OUTPUT "${_android_host}"
    COMMAND "${CMAKE_COMMAND}" -E env "ANDROID_HOME=${_android_sdk}" "ANDROID_SDK_ROOT=${_android_sdk}"
      "${Java_JAVA_EXECUTABLE}" -classpath "${_android_wrapper}.jar"
      org.gradle.wrapper.GradleWrapperMain -p "${_android_project}"
      --max-workers=2 assembleRelease
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${_android_stage}"
    COMMAND "${CMAKE_COMMAND}" -E copy "${_android_project}/build/outputs/aar/haxeon-host-release.aar" "${_android_host}"
    COMMAND "${CMAKE_COMMAND}" -E touch "${_android_host}"
    DEPENDS ${_android_inputs} ${_android_sources} "${_android_wrapper}.jar" "${_android_wrapper}.properties"
      "${CMAKE_SOURCE_DIR}/native/runtime.cmake" "${CMAKE_SOURCE_DIR}/cmake/haxeon-glob.cmake"
      "${CMAKE_SOURCE_DIR}/cmake/haxeon-blake3.cmake" "${CMAKE_SOURCE_DIR}/cmake/libffi-version.cmake"
      "${CMAKE_SOURCE_DIR}/vendor/hashlink/cmake/hl-sources.cmake" "${CMAKE_SOURCE_DIR}/vendor/libffi/configure.ac"
    COMMENT "Building the Android host library with Gradle"
    VERBATIM)
  add_custom_target(haxeon-android-sdk DEPENDS "${_android_host}")
  add_dependencies(haxeon-android-sdk haxeon-platforms)
  add_dependencies(haxeon-sdk haxeon-android-sdk)
endif()
