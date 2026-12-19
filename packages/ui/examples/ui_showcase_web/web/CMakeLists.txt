# The showcase's web host (docs/design/PROJECT_BUILDS.md, Web runner): its native packages built with Emscripten, and the
# fonts its page loads from host/fonts, cut down to the glyphs the showcase's sources use.
cmake_minimum_required(VERSION 3.24)
project(ui_showcase_web_host LANGUAGES C CXX)

include("${HAXEON_GENERATED_DIR}/haxeon.cmake")
find_package(Haxeon REQUIRED)
haxeon_add_web_host(ui_showcase_web_host)

find_package(Python3 COMPONENTS Interpreter REQUIRED)
cmake_path(GET CMAKE_CURRENT_SOURCE_DIR PARENT_PATH showcase_web_dir)
cmake_path(GET showcase_web_dir PARENT_PATH examples_dir)
cmake_path(GET examples_dir PARENT_PATH ui_dir)
set(font_source_dir "${ui_dir}/../../vendor/nativekit/modules/canvas/vendor/skribidi/example/data")
set(font_dir "${CMAKE_BINARY_DIR}/host/fonts")
set(font_names IBMPlexSans-Regular.ttf IBMPlexSans-Bold.ttf IBMPlexSans-Italic.ttf IBMPlexSansArabic-Regular.ttf IBMPlexSansHebrew-Regular.ttf IBMPlexSansJP-Regular.ttf NotoEmoji-Regular.ttf)
list(TRANSFORM font_names PREPEND "${font_source_dir}/" OUTPUT_VARIABLE font_sources)
list(TRANSFORM font_names PREPEND "${font_dir}/" OUTPUT_VARIABLE fonts)
file(GLOB_RECURSE showcase_sources CONFIGURE_DEPENDS "${examples_dir}/ui_showcase/*.hx")
add_custom_command(OUTPUT ${fonts}
  COMMAND "${Python3_EXECUTABLE}" "${ui_dir}/tools/subset-showcase-fonts.py" --source-dir "${font_source_dir}"
    --showcase-dir "${examples_dir}/ui_showcase" --output-dir "${font_dir}"
  DEPENDS "${ui_dir}/tools/subset-showcase-fonts.py" ${font_sources} ${showcase_sources}
  COMMENT "Subsetting the showcase's fonts"
  VERBATIM)
add_custom_target(ui_showcase_web_fonts DEPENDS ${fonts})
add_dependencies(ui_showcase_web_host ui_showcase_web_fonts)
