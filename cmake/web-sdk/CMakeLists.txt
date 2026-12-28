# The SDK's prebuilt web hosts of one text engine (scripts/build-web-sdk.sh, which configures this once for each). A host is
# what an app's web runner would build (templates/app/web/CMakeLists.txt), and its packages' libraries are the same objects
# in every host here: what differs is the memory contract, set where the host is linked, and which packages it has. So they are
# built once, and each host is a link of its own.
#
#   HAXEON_WEB_SDK_HOSTS   a list of <name>:<partitioned or host-managed>:<audio or no-audio>
#   HAXEON_WEB_SDK_OUTPUT  a host goes to <output>/<name>/host
cmake_minimum_required(VERSION 3.24)
project(haxeon_web_sdk LANGUAGES C CXX)

include("${HAXEON_GENERATED_DIR}/haxeon.cmake")
find_package(Haxeon REQUIRED)

foreach(_host IN LISTS HAXEON_WEB_SDK_HOSTS)
  if(NOT _host MATCHES "^([a-z-]+):(partitioned|host-managed):(audio|no-audio)$")
    message(FATAL_ERROR "HAXEON_WEB_SDK_HOSTS: ${_host} is not <name>:<partitioned|host-managed>:<audio|no-audio>")
  endif()
  set(_name "${CMAKE_MATCH_1}")
  set(_mode "${CMAKE_MATCH_2}")
  set(_packages ${HAXEON_PACKAGES})
  set(_exports "${HAXEON_WEB_EXPORTS}")
  if(CMAKE_MATCH_3 STREQUAL "no-audio")
    list(REMOVE_ITEM _packages audio)
    set(_exports "${HAXEON_WEB_EXPORTS_NO_AUDIO}")
  endif()
  haxeon_add_web_host(haxeon_web_host_${_name}
    MEMORY_MODE ${_mode}
    PACKAGES ${_packages}
    EXPORTS "${_exports}"
    DIRECTORY "${HAXEON_WEB_SDK_OUTPUT}/${_name}/host")
endforeach()
