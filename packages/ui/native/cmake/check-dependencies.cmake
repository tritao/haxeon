if(NOT DEFINED NK_REPO_DIR OR NOT EXISTS "${NK_REPO_DIR}/CMakeLists.txt")
    message(FATAL_ERROR "NK_REPO_DIR must point to the UI package's native project")
endif()

set(dependencies budouxc harfbuzz libunibreak nanovg sheenbidi skribidi)
set(licenses
    budouxc/LICENSE
    harfbuzz/COPYING
    libunibreak/LICENCE
    nanovg/LICENSE.txt
    sheenbidi/LICENSE
    skribidi/LICENSE)

foreach(dependency IN LISTS dependencies)
    execute_process(
        COMMAND git -C "${NK_REPO_DIR}" ls-files -s --
            "modules/canvas/vendor/${dependency}"
        RESULT_VARIABLE git_result
        OUTPUT_VARIABLE git_output
        ERROR_VARIABLE git_error
        OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT git_result EQUAL 0)
        message(FATAL_ERROR "git ls-files failed for ${dependency}: ${git_error}")
    endif()
    string(REGEX MATCH "160000 ([0-9a-f]+)" _ "${git_output}")
    set(expected "${CMAKE_MATCH_1}")
    if(NOT expected)
        message(FATAL_ERROR "${dependency} is not pinned as a gitlink")
    endif()

    execute_process(
        COMMAND git -C "${NK_REPO_DIR}/modules/canvas/vendor/${dependency}" rev-parse HEAD
        RESULT_VARIABLE git_result
        OUTPUT_VARIABLE actual
        ERROR_VARIABLE git_error
        OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT git_result EQUAL 0)
        message(FATAL_ERROR "git rev-parse failed for ${dependency}: ${git_error}")
    endif()
    if(NOT actual STREQUAL expected)
        message(FATAL_ERROR
            "${dependency} revision mismatch: expected ${expected}, found ${actual}")
    endif()
endforeach()

foreach(license IN LISTS licenses)
    set(license_path "${NK_REPO_DIR}/modules/canvas/vendor/${license}")
    if(NOT EXISTS "${license_path}")
        message(FATAL_ERROR "missing dependency license: modules/canvas/vendor/${license}")
    endif()
    file(SIZE "${license_path}" license_size)
    if(license_size EQUAL 0)
        message(FATAL_ERROR "empty dependency license: modules/canvas/vendor/${license}")
    endif()
endforeach()

# Enforce the one-way boundary between NativeKit's general-purpose 2D/text/compositor
# layer (nativekit_canvas.h) and Haxeon's retained layout-session bridge (nativekit_ui_layout.h).
if(NOT DEFINED NK_CANVAS_DIR)
    set(NK_CANVAS_DIR "${NK_REPO_DIR}/../../../vendor/nativekit/modules/canvas")
endif()
file(GLOB_RECURSE nkui_core_files
    "${NK_CANVAS_DIR}/include/*"
    "${NK_CANVAS_DIR}/src/*")
foreach(core_file IN LISTS nkui_core_files)
    file(READ "${core_file}" core_contents)
    if(core_contents MATCHES "#[ \t]*include[ \t]+[\"<](nativekit_ui_layout\\.h|layout/)")
        message(FATAL_ERROR
            "Core nativekit_canvas file must not depend on the layout bridge: ${core_file}")
    endif()
endforeach()

message(STATUS "PASS: Haxeon UI dependency revisions, licenses, and core/layout boundary are valid")
