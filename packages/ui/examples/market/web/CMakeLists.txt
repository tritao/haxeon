# The app's native host for the web: its native packages, built with Emscripten into the module the page loads beside the
# program (docs/design/PROJECT_BUILDS.md, Web runner). `haxeon build --target wasm32` (or wasm-gc) configures it with emcmake
# for release builds when available, and whenever a package needs native code outside the SDK's prebuilt host.
# Add the app's own sources with haxeon_add_web_host's SOURCES.
cmake_minimum_required(VERSION 3.24)
project(haxeon_web_host LANGUAGES C CXX)

include("${HAXEON_GENERATED_DIR}/haxeon.cmake")
find_package(Haxeon REQUIRED)
set(NKCANVAS_EMBED_DEFAULT_FONT OFF CACHE BOOL "" FORCE)
set(NKCANVAS_WEB_CANVAS_TEXT ON CACHE BOOL "" FORCE)
haxeon_add_web_host(haxeon_web_host)
