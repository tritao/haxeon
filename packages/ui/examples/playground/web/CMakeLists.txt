cmake_minimum_required(VERSION 3.24)
project(haxeon_playground_host LANGUAGES C CXX)

include("${HAXEON_GENERATED_DIR}/haxeon.cmake")
find_package(Haxeon REQUIRED)
haxeon_add_web_host(haxeon_playground_host)

cmake_path(GET CMAKE_CURRENT_SOURCE_DIR PARENT_PATH playground_dir)
cmake_path(GET playground_dir PARENT_PATH examples_dir)
cmake_path(GET examples_dir PARENT_PATH ui_dir)
set(font_source_dir "${ui_dir}/../../vendor/nativekit/modules/canvas/vendor/skribidi/example/data")
set(font_dir "${CMAKE_BINARY_DIR}/host/fonts")
set(font_names
  IBMPlexSans-Regular.ttf
  IBMPlexSans-Bold.ttf
  IBMPlexMono-Regular.ttf
  IBMPlexMono-Bold.ttf
)

set(copied_fonts)
foreach(font_name IN LISTS font_names)
  set(src_font "${font_source_dir}/${font_name}")
  set(dst_font "${font_dir}/${font_name}")
  add_custom_command(
    OUTPUT "${dst_font}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${font_dir}"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${src_font}" "${dst_font}"
    DEPENDS "${src_font}"
    COMMENT "Staging playground font ${font_name}"
    VERBATIM
  )
  list(APPEND copied_fonts "${dst_font}")
endforeach()
add_custom_target(haxeon_playground_fonts DEPENDS ${copied_fonts})
add_dependencies(haxeon_playground_host haxeon_playground_fonts)
