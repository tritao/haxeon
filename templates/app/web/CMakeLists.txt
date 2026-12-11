# The app's native host for the web: its native packages, built with Emscripten into the module the page loads beside the
# program (docs/design/PROJECT_BUILDS.md, Web runner). `haxeon build --target wasm32` (or wasm-gc) configures it with emcmake
# when a package the app depends on has native code the SDK's prebuilt host lacks; add sources of the app's own with
# haxeon_add_web_host's SOURCES.
cmake_minimum_required(VERSION 3.24)
project(haxeon_web_host LANGUAGES C CXX)

include("${HAXEON_GENERATED_DIR}/haxeon.cmake")
find_package(Haxeon REQUIRED)
haxeon_add_web_host(haxeon_web_host)
