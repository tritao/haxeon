# The showcase's own native code on the web: the diagnostics its page reads when the program fails
# (../bindings/nativekit-ui-showcase.hxi). Built into the app's web host with every other native package.
cmake_minimum_required(VERSION 3.24)
project(nkui_showcase_host LANGUAGES C CXX)

if(EMSCRIPTEN)
  add_library(nkui_showcase_host STATIC showcase_host.cpp)
  target_link_libraries(nkui_showcase_host PRIVATE NativeKit::nativekit)
else()
  # Desktop builds do not use the browser diagnostic bridge; provide a no-op shared library target so
  # standalone native builds and desktop app runners both resolve the package cleanly.
  add_library(nkui_showcase_host SHARED showcase_host_stub.c)
  set_target_properties(nkui_showcase_host PROPERTIES
    PREFIX ""
    SUFFIX ".hdll"
    OUTPUT_NAME "haxeon-ui-showcase"
  )
  if(DEFINED HAXEON_NATIVE_OUTPUT_DIR)
    set_target_properties(nkui_showcase_host PROPERTIES
      LIBRARY_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}"
      RUNTIME_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}"
    )
  endif()
endif()
