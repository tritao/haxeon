# Installs the Android toolchain pinned in native/android/versions.txt (command-line tools, platform-tools, platform,
# build tools, NDK, CMake) into ANDROID_HOME (or ANDROID_SDK_ROOT), else .tools/android-sdk beside the checkout or
# installed SDK (where scripts/android-env.sh and `haxeon` look):
#
#   cmake -P cmake/haxeon-android-toolchain.cmake
#
# If cmdline-tools/latest/bin/sdkmanager is not present yet, this script downloads and extracts the pinned official
# Android command-line tools archive automatically before invoking sdkmanager.
cmake_minimum_required(VERSION 3.24)

get_filename_component(root "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
# The pins: native/android in a checkout, platforms/android in an SDK.
set(versions "${root}/native/android/versions.txt")
if(NOT EXISTS "${versions}")
  set(versions "${root}/platforms/android/versions.txt")
endif()
file(STRINGS "${versions}" pins)
foreach(pin IN LISTS pins)
  if(pin MATCHES "^([a-z-]+)=(.+)$")
    string(REPLACE "-" "_" key "${CMAKE_MATCH_1}")
    set(pinned_${key} "${CMAKE_MATCH_2}")
  endif()
endforeach()

set(sdk "$ENV{ANDROID_HOME}")
if(NOT sdk)
  set(sdk "$ENV{ANDROID_SDK_ROOT}")
endif()
if(NOT sdk)
  set(sdk "${root}/.tools/android-sdk")
endif()

if(CMAKE_HOST_WIN32)
  set(host_tag "win")
  set(sdkmanager "${sdk}/cmdline-tools/latest/bin/sdkmanager.bat")
elseif(CMAKE_HOST_APPLE)
  set(host_tag "mac")
  set(sdkmanager "${sdk}/cmdline-tools/latest/bin/sdkmanager")
else()
  set(host_tag "linux")
  set(sdkmanager "${sdk}/cmdline-tools/latest/bin/sdkmanager")
endif()

if(NOT EXISTS "${sdkmanager}")
  if(NOT pinned_cmdline_tools)
    message(FATAL_ERROR "No sdkmanager at ${sdkmanager} and no cmdline-tools pin in ${versions}")
  endif()
  set(cmdline_url "$ENV{HAXEON_ANDROID_CMDLINE_URL}")
  set(download_args TLS_VERIFY ON STATUS download_status SHOW_PROGRESS)
  if(NOT cmdline_url)
    set(cmdline_url "https://dl.google.com/android/repository/commandlinetools-${host_tag}-${pinned_cmdline_tools}_latest.zip")
    set(cmdline_sha256 "${pinned_cmdline_tools_sha256_${host_tag}}")
    if(cmdline_sha256)
      list(PREPEND download_args EXPECTED_HASH "SHA256=${cmdline_sha256}")
    endif()
  endif()
  set(cmdline_zip "${sdk}/.cmdline-tools-download.zip")
  set(cmdline_stage "${sdk}/.cmdline-tools-stage")
  file(MAKE_DIRECTORY "${sdk}")
  message(STATUS "Downloading Android command-line tools (${pinned_cmdline_tools}) into ${sdk}")
  file(DOWNLOAD "${cmdline_url}" "${cmdline_zip}" ${download_args})
  list(GET download_status 0 download_code)
  if(NOT download_code EQUAL 0)
    list(GET download_status 1 download_message)
    file(REMOVE "${cmdline_zip}")
    message(FATAL_ERROR "Failed to download ${cmdline_url}: ${download_message}")
  endif()
  file(REMOVE_RECURSE "${cmdline_stage}")
  file(ARCHIVE_EXTRACT INPUT "${cmdline_zip}" DESTINATION "${cmdline_stage}")
  file(REMOVE "${cmdline_zip}")
  file(MAKE_DIRECTORY "${sdk}/cmdline-tools")
  file(REMOVE_RECURSE "${sdk}/cmdline-tools/latest")
  file(RENAME "${cmdline_stage}/cmdline-tools" "${sdk}/cmdline-tools/latest")
  file(REMOVE_RECURSE "${cmdline_stage}")
  if(NOT EXISTS "${sdkmanager}")
    message(FATAL_ERROR "Extracted command-line tools did not produce ${sdkmanager}")
  endif()
endif()

message(STATUS "Installing the pinned Android toolchain into ${sdk}")
# sdkmanager asks to accept each licence; the toolchain cannot install without them.
string(REPEAT "y\n" 20 accept)
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/android-licences.txt" "${accept}")
execute_process(COMMAND "${sdkmanager}" "--sdk_root=${sdk}" --licenses
  INPUT_FILE "${CMAKE_CURRENT_BINARY_DIR}/android-licences.txt" OUTPUT_QUIET RESULT_VARIABLE result)
file(REMOVE "${CMAKE_CURRENT_BINARY_DIR}/android-licences.txt")
if(NOT result EQUAL 0)
  message(FATAL_ERROR "sdkmanager --licenses failed (${result})")
endif()
execute_process(COMMAND "${sdkmanager}" "--sdk_root=${sdk}" --install platform-tools
    "platforms;android-${pinned_platform}" "build-tools;${pinned_build_tools}" "ndk;${pinned_ndk}"
    "cmake;${pinned_cmake}"
  RESULT_VARIABLE result)
if(NOT result EQUAL 0)
  message(FATAL_ERROR "sdkmanager --install failed (${result})")
endif()
