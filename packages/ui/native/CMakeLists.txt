cmake_minimum_required(VERSION 3.21)

project(UIKit VERSION 0.1.0 LANGUAGES C CXX)

include(GNUInstallDirs)
include(CTest)

# The native project lives in the package's native/ directory; the Haxe sources, bindings, tools, examples and assets it
# builds or ships sit beside it in the package.
cmake_path(GET CMAKE_CURRENT_SOURCE_DIR PARENT_PATH NKUI_PACKAGE_DIR)

# NativeKit comes from the nativekit package when UIKit is built as a package: its targets in an app's graph (the runner adds
# it first), its build in the shared native cache otherwise (find_package(NativeKitPackage), from the CMAKE_PREFIX_PATH Haxeon
# gives), and UIKit reads NativeKit's private headers from the package's sources. Built on its own, for its tools and tests,
# UIKit adds NativeKit itself, from NATIVEKIT_DIR or the repository's submodule.
if(NOT TARGET NativeKit::nativekit)
    find_package(NativeKitPackage CONFIG QUIET)
endif()
if(TARGET NativeKit::nativekit AND DEFINED NATIVEKIT_SOURCE_DIR)
    set(NKUI_NATIVEKIT_DIR "${NATIVEKIT_SOURCE_DIR}")
else()
    set(NKUI_NATIVEKIT_DIR "$ENV{NATIVEKIT_DIR}" CACHE PATH
        "Path to the NativeKit source checkout")
    if(NOT NKUI_NATIVEKIT_DIR)
        set(NKUI_NATIVEKIT_DIR "${NKUI_PACKAGE_DIR}/../../vendor/nativekit" CACHE PATH
            "Path to the NativeKit source checkout" FORCE)
    endif()
endif()
if(NOT TARGET NativeKit::nativekit)
    set(NK_BUILD_GPU ON CACHE BOOL "Build NativeKit GPU for UIKit" FORCE)
    add_subdirectory("${NKUI_NATIVEKIT_DIR}" "${CMAKE_BINARY_DIR}/nativekit")
endif()

if(NOT TARGET NativeKit::nativekit OR NOT TARGET NativeKit::gpu)
    message(FATAL_ERROR "UIKit requires NativeKit::nativekit and NativeKit::gpu")
endif()

set(NK_LIBRARY_TYPE STATIC)
if(NK_BUILD_SHARED AND NOT EMSCRIPTEN)
    set(NK_LIBRARY_TYPE SHARED)
endif()

if(NOT DEFINED NKUI_VENDOR_DIR)
    set(NKUI_VENDOR_DIR "${CMAKE_CURRENT_SOURCE_DIR}/vendor")
endif()

option(NKUI_ENABLE_SECTION_GC
    "Compile UI code into discardable sections and garbage-collect unused sections"
    ON)
option(NKUI_ENABLE_BUDOUX
    "Enable Skribidi's language-specific BudouX word-break models"
    OFF)

include(cmake/SkribidiSubmodules.cmake)
include(cmake/NanoVGSubmodules.cmake)

# The text engine decodes bitmap color glyphs with it, so its own test programs link it too.
add_library(nkui_image_decode STATIC src/image_decode.cpp)
target_compile_features(nkui_image_decode PRIVATE cxx_std_20)
target_include_directories(nkui_image_decode PRIVATE "${NKUI_VENDOR_DIR}/nanovg/src")
set_target_properties(nkui_image_decode PROPERTIES
    POSITION_INDEPENDENT_CODE ON
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN YES)

add_library(nativekit_ui ${NK_LIBRARY_TYPE}
    src/api.cpp
    src/compositor/compositor.cpp
    src/compositor/render_plan.cpp
    src/display_list/display_list.cpp
    src/layout/paint_scene.cpp
    src/layout/layout_render_compiler.cpp
    src/prepare/nanovg_path.cpp
    src/prepare/text_engine.cpp
    src/prepare/system_fonts.cpp
    src/render/frame_resources.cpp
    src/render/render_plan_executor.cpp
    src/render/sealed_render_plan.cpp
    src/render/ui_renderer.cpp)
if(EMSCRIPTEN)
    set(NKUI_DEFAULT_FONT "${NKUI_PACKAGE_DIR}/assets/fonts/IBMPlexSans-Regular.ttf")
    set(NKUI_DEFAULT_FONT_LICENSE "${NKUI_PACKAGE_DIR}/assets/fonts/IBM-Plex-OFL.txt")
    target_link_options(nativekit_ui INTERFACE
        "--embed-file=${NKUI_DEFAULT_FONT}@/ui/fonts/IBMPlexSans-Regular.ttf"
        "--embed-file=${NKUI_DEFAULT_FONT_LICENSE}@/ui/fonts/IBM-Plex-OFL.txt")
    set_property(TARGET nativekit_ui APPEND PROPERTY INTERFACE_LINK_DEPENDS
        "${NKUI_DEFAULT_FONT}" "${NKUI_DEFAULT_FONT_LICENSE}")
endif()
add_library(NativeKit::ui ALIAS nativekit_ui)
target_compile_features(nativekit_ui PRIVATE cxx_std_20)
if(NK_ENABLE_NO_EXCEPTIONS)
    target_compile_definitions(nativekit_ui PRIVATE NK_ENABLE_NO_EXCEPTIONS=1)
    if(MSVC)
        target_compile_options(nativekit_ui PRIVATE /EHs-c-)
    else()
        target_compile_options(nativekit_ui PRIVATE -fno-exceptions)
    endif()
endif()
target_include_directories(nativekit_ui
    PUBLIC
        $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
        $<BUILD_INTERFACE:${NKUI_NATIVEKIT_DIR}/include>
        $<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>
    PRIVATE src)
target_include_directories(nativekit_ui PRIVATE "${NKUI_VENDOR_DIR}/nanovg/src")
target_include_directories(nativekit_ui PRIVATE "${NKUI_NATIVEKIT_DIR}/src")
target_include_directories(nativekit_ui PRIVATE "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
target_link_libraries(nativekit_ui PUBLIC NativeKit::gpu
    PRIVATE nkui_skribidi nkui_sheenbidi nkui_nanovg_core nkui_image_decode)
if(UNIX AND NOT APPLE AND NOT ANDROID AND NOT EMSCRIPTEN)
    find_package(PkgConfig QUIET)
    if(PkgConfig_FOUND)
        pkg_check_modules(FONTCONFIG QUIET IMPORTED_TARGET fontconfig)
    endif()
    if(TARGET PkgConfig::FONTCONFIG AND NOT CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
        set(NKUI_HAS_FONTCONFIG ON PARENT_SCOPE)
    endif()
endif()
# Every target that compiles src/prepare/system_fonts.cpp finds the platform's fonts as the library does.
function(nkui_use_system_fonts target)
    if(TARGET PkgConfig::FONTCONFIG)
        target_link_libraries(${target} PRIVATE PkgConfig::FONTCONFIG)
        target_compile_definitions(${target} PRIVATE NKUI_HAS_FONTCONFIG=1)
    elseif(APPLE)
        target_link_libraries(${target} PRIVATE "-framework CoreText" "-framework CoreFoundation")
    endif()
endfunction()
nkui_use_system_fonts(nativekit_ui)
target_compile_definitions(nativekit_ui PRIVATE NKUI_BUILDING_LIBRARY)
if(NK_ENABLE_SANITIZERS AND CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    target_compile_options(nativekit_ui PRIVATE
        -fsanitize=address,undefined -fno-omit-frame-pointer)
    target_link_options(nativekit_ui PRIVATE -fsanitize=address,undefined)
endif()
set_target_properties(nativekit_ui PROPERTIES
    EXPORT_NAME ui
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN YES
    VERSION ${PROJECT_VERSION}
    SOVERSION 0)

if(NKUI_ENABLE_SECTION_GC AND
   CMAKE_C_COMPILER_ID MATCHES "GNU|Clang|AppleClang" AND
   CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang|AppleClang")
    set(NKUI_SIZE_TARGETS
        nativekit_ui harfbuzz nkui_sheenbidi nkui_libunibreak
        nkui_skribidi nkui_nanovg_core nkui_image_decode)
    if(TARGET nkui_budouxc)
        list(APPEND NKUI_SIZE_TARGETS nkui_budouxc)
    endif()
    foreach(NKUI_SIZE_TARGET IN LISTS NKUI_SIZE_TARGETS)
        target_compile_options(${NKUI_SIZE_TARGET} PRIVATE
            -ffunction-sections -fdata-sections)
    endforeach()
    if(NK_LIBRARY_TYPE STREQUAL "SHARED" AND NOT APPLE)
        target_link_options(nativekit_ui PRIVATE -Wl,--gc-sections)
    endif()
endif()

if(NK_BUILD_TESTS)
    add_test(NAME nativekit_ui_dependencies
        COMMAND "${CMAKE_COMMAND}"
            "-DNK_REPO_DIR=${CMAKE_CURRENT_SOURCE_DIR}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/check-dependencies.cmake")
    if(WIN32 OR APPLE OR (UNIX AND NOT ANDROID AND NOT EMSCRIPTEN))
        add_executable(nativekit_ui_backend_smoke_test
            tests/backend_renderer_smoke.cpp)
        target_compile_definitions(nativekit_ui_backend_smoke_test PRIVATE NKGPU_TESTING=1)
        target_compile_definitions(nativekit_ui_backend_smoke_test PRIVATE
            NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
        target_include_directories(nativekit_ui_backend_smoke_test PRIVATE
            "${NKUI_NATIVEKIT_DIR}/src" "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
        target_link_libraries(nativekit_ui_backend_smoke_test PRIVATE
            NativeKit::ui NativeKit::gpu NativeKit::nativekit)
        set(NKUI_BACKEND_SMOKE_REGISTERED OFF)
        if(WIN32 OR APPLE)
            add_test(NAME nativekit_ui_backend_smoke
                COMMAND nativekit_ui_backend_smoke_test)
            set(NKUI_BACKEND_SMOKE_REGISTERED ON)
        else()
            find_program(NKUI_BACKEND_XVFB_RUN xvfb-run)
            if(NKUI_BACKEND_XVFB_RUN)
                add_test(NAME nativekit_ui_backend_smoke
                    COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
                        $<TARGET_FILE:nativekit_ui_backend_smoke_test>)
                set_tests_properties(nativekit_ui_backend_smoke PROPERTIES
                    ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
                set(NKUI_BACKEND_SMOKE_REGISTERED ON)
                # Again with GTK rendering on NativeKit's render thread, the threaded frame path the other desktops
                # and the phones ship (src/linux/gtk_render_thread.hpp in NativeKit).
                add_test(NAME nativekit_ui_backend_smoke_render_thread
                    COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
                        $<TARGET_FILE:nativekit_ui_backend_smoke_test>)
                set_tests_properties(nativekit_ui_backend_smoke_render_thread PROPERTIES
                    ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1;NK_GTK_RENDER_THREAD=1"
                    LABELS "graphics;gpu;ui;render-thread"
                    TIMEOUT 45)
            endif()
        endif()
        if(NKUI_BACKEND_SMOKE_REGISTERED)
            set_tests_properties(nativekit_ui_backend_smoke PROPERTIES
                LABELS "graphics;gpu;ui"
                TIMEOUT 45)
        endif()
    endif()
    if(NKUI_BACKEND_XVFB_RUN)
        add_executable(nativekit_ui_stream_buffers_test
            tests/stream_buffers.cpp src/render/ui_renderer.cpp
            src/prepare/text_engine.cpp src/prepare/system_fonts.cpp
            src/prepare/nanovg_path.cpp src/render/frame_resources.cpp
            src/display_list/display_list.cpp)
        target_compile_features(nativekit_ui_stream_buffers_test PRIVATE cxx_std_20)
        target_compile_definitions(nativekit_ui_stream_buffers_test PRIVATE NKGPU_TESTING=1)
        target_include_directories(nativekit_ui_stream_buffers_test PRIVATE src
            "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
        target_link_libraries(nativekit_ui_stream_buffers_test PRIVATE
            NativeKit::ui NativeKit::gpu NativeKit::nativekit nkui_nanovg_core nkui_skribidi nkui_sheenbidi nkui_image_decode)
        nkui_use_system_fonts(nativekit_ui_stream_buffers_test)
        find_package(OpenGL REQUIRED)
        target_link_libraries(nativekit_ui_stream_buffers_test PRIVATE OpenGL::GL)
        add_test(NAME nativekit_ui_stream_buffers COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
            $<TARGET_FILE:nativekit_ui_stream_buffers_test>)
        set_tests_properties(nativekit_ui_stream_buffers PROPERTIES
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1" LABELS "graphics;gpu;ui" TIMEOUT 30)
    endif()
    add_executable(nativekit_ui_abi_test tests/abi.c)
    target_compile_definitions(nativekit_ui_abi_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_link_libraries(nativekit_ui_abi_test PRIVATE NativeKit::ui)
    add_test(NAME nativekit_ui_abi COMMAND nativekit_ui_abi_test)
    add_executable(nativekit_ui_display_list_test
        tests/display_list.cpp
        src/display_list/display_list.cpp)
    target_include_directories(nativekit_ui_display_list_test PRIVATE src)
    add_test(NAME nativekit_ui_display_list COMMAND nativekit_ui_display_list_test)
    add_executable(nativekit_ui_image_pixels_test tests/image_pixels.cpp)
    target_include_directories(nativekit_ui_image_pixels_test PRIVATE src)
    add_test(NAME nativekit_ui_image_pixels COMMAND nativekit_ui_image_pixels_test)
    add_executable(nativekit_ui_nanovg_recorder_test
        tests/nanovg_recorder.cpp
        src/prepare/nanovg_recorder.cpp)
    target_include_directories(nativekit_ui_nanovg_recorder_test PRIVATE src)
    target_link_libraries(nativekit_ui_nanovg_recorder_test PRIVATE nkui_nanovg_core)
    add_test(NAME nativekit_ui_nanovg_recorder COMMAND nativekit_ui_nanovg_recorder_test)
    add_executable(nativekit_ui_nanovg_path_test
        tests/nanovg_path.cpp
        src/prepare/nanovg_recorder.cpp
        src/prepare/nanovg_path.cpp)
    target_include_directories(nativekit_ui_nanovg_path_test PRIVATE src)
    target_link_libraries(nativekit_ui_nanovg_path_test PRIVATE nkui_nanovg_core)
    add_test(NAME nativekit_ui_nanovg_path COMMAND nativekit_ui_nanovg_path_test)
    add_executable(nativekit_ui_text_engine_test
        tests/text_engine.cpp
        src/prepare/text_engine.cpp
        src/prepare/system_fonts.cpp)
    target_include_directories(nativekit_ui_text_engine_test PRIVATE src)
    target_compile_definitions(nativekit_ui_text_engine_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf"
        NKUI_TEST_MONO_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexMono-Regular.ttf"
        NKUI_TEST_COLOR_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/NotoColorEmoji-Regular.ttf"
        NKUI_TEST_BITMAP_EMOJI_FONT_PATH="${CMAKE_CURRENT_SOURCE_DIR}/tests/data/NotoColorEmoji-CBDT-subset.ttf")
    target_link_libraries(nativekit_ui_text_engine_test PRIVATE nkui_skribidi nkui_sheenbidi nkui_image_decode)
    nkui_use_system_fonts(nativekit_ui_text_engine_test)
    add_test(NAME nativekit_ui_text_engine COMMAND nativekit_ui_text_engine_test)
    add_executable(nativekit_ui_system_fonts_test tests/system_fonts.cpp src/prepare/system_fonts.cpp)
    target_include_directories(nativekit_ui_system_fonts_test PRIVATE src)
    target_compile_definitions(nativekit_ui_system_fonts_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf"
        NKUI_TEST_MONO_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexMono-Regular.ttf")
    target_link_libraries(nativekit_ui_system_fonts_test PRIVATE nkui_skribidi nkui_sheenbidi)
    nkui_use_system_fonts(nativekit_ui_system_fonts_test)
    add_test(NAME nativekit_ui_system_fonts COMMAND nativekit_ui_system_fonts_test)
    add_executable(nativekit_ui_compositor_test
        tests/compositor.cpp
        src/compositor/compositor.cpp
        src/compositor/render_plan.cpp
        src/display_list/display_list.cpp)
    target_include_directories(nativekit_ui_compositor_test PRIVATE src)
    add_test(NAME nativekit_ui_compositor COMMAND nativekit_ui_compositor_test)
    add_executable(nativekit_ui_frame_resources_test
        tests/frame_resources.cpp
        src/display_list/display_list.cpp
        src/prepare/nanovg_recorder.cpp
        src/prepare/nanovg_path.cpp
        src/render/frame_resources.cpp)
    target_include_directories(nativekit_ui_frame_resources_test PRIVATE
        src "${NKUI_NATIVEKIT_DIR}/include")
    target_link_libraries(nativekit_ui_frame_resources_test PRIVATE
        nkui_nanovg_core NativeKit::nativekit)
    add_test(NAME nativekit_ui_frame_resources COMMAND nativekit_ui_frame_resources_test)
    add_executable(nativekit_ui_layout_render_compiler_test
        tests/layout_render_compiler.cpp
        src/layout/paint_scene.cpp
        src/layout/layout_render_compiler.cpp
        src/display_list/display_list.cpp
        src/prepare/nanovg_path.cpp
        src/prepare/text_engine.cpp
        src/prepare/system_fonts.cpp
    src/render/frame_resources.cpp
    src/render/render_plan_executor.cpp
    src/render/sealed_render_plan.cpp
    src/compositor/compositor.cpp
    src/compositor/render_plan.cpp)
    target_include_directories(nativekit_ui_layout_render_compiler_test PRIVATE
        src include "${NKUI_NATIVEKIT_DIR}/include" "${NKUI_NATIVEKIT_DIR}/modules/gpu/include")
    target_compile_definitions(nativekit_ui_layout_render_compiler_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_link_libraries(nativekit_ui_layout_render_compiler_test PRIVATE
        nkui_nanovg_core nkui_skribidi nkui_sheenbidi NativeKit::nativekit nkui_image_decode)
    nkui_use_system_fonts(nativekit_ui_layout_render_compiler_test)
    add_test(NAME nativekit_ui_layout_render_compiler
        COMMAND nativekit_ui_layout_render_compiler_test)
    add_executable(nativekit_ui_layout_session_test
        tests/layout_session.cpp)
    target_compile_definitions(nativekit_ui_layout_session_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_link_libraries(nativekit_ui_layout_session_test PRIVATE NativeKit::ui)
    add_test(NAME nativekit_ui_layout_session COMMAND nativekit_ui_layout_session_test)
    if(TARGET NativeKit::gpu)
        add_executable(nativekit_ui_path_cache_retention_test tests/path_cache_retention.cpp)
        target_link_libraries(nativekit_ui_path_cache_retention_test PRIVATE NativeKit::ui)
        add_executable(nativekit_ui_public_renderer_smoke_test
            tests/public_renderer_smoke.cpp)
        target_compile_definitions(nativekit_ui_public_renderer_smoke_test PRIVATE
            NKGPU_TESTING=1)
        target_include_directories(nativekit_ui_public_renderer_smoke_test PRIVATE
            "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
        target_compile_definitions(nativekit_ui_public_renderer_smoke_test PRIVATE
            NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
        target_link_libraries(nativekit_ui_public_renderer_smoke_test PRIVATE
            NativeKit::ui)
        if(NOT EMSCRIPTEN AND NOT ANDROID)
            find_package(OpenGL QUIET)
            if(TARGET OpenGL::GL)
                target_link_libraries(nativekit_ui_public_renderer_smoke_test PRIVATE
                    OpenGL::GL)
            endif()
        endif()
        add_executable(nativekit_ui_session_render_smoke_test
            tests/session_render_smoke.cpp)
        target_compile_definitions(nativekit_ui_session_render_smoke_test PRIVATE
            NKGPU_TESTING=1)
        target_include_directories(nativekit_ui_session_render_smoke_test PRIVATE
            "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
        target_compile_definitions(nativekit_ui_session_render_smoke_test PRIVATE
            NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
        target_link_libraries(nativekit_ui_session_render_smoke_test PRIVATE
            NativeKit::ui)
        if(NOT EMSCRIPTEN AND NOT ANDROID)
            find_package(OpenGL QUIET)
            if(TARGET OpenGL::GL)
                target_link_libraries(nativekit_ui_session_render_smoke_test PRIVATE
                    OpenGL::GL)
            endif()
        endif()
    endif()
    find_program(NKUI_BACKEND_XVFB_RUN xvfb-run)
    if(NKUI_BACKEND_XVFB_RUN AND TARGET nativekit_ui_path_cache_retention_test)
        add_test(NAME nativekit_ui_path_cache_retention
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_path_cache_retention_test>)
        set_tests_properties(nativekit_ui_path_cache_retention PROPERTIES
            LABELS "graphics;ui" TIMEOUT 30 ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
    endif()
    if(NKUI_BACKEND_XVFB_RUN AND TARGET nativekit_ui_public_renderer_smoke_test)
        add_test(NAME nativekit_ui_public_renderer_smoke
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
                $<TARGET_FILE:nativekit_ui_public_renderer_smoke_test>)
        add_test(NAME nativekit_ui_stress
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
                $<TARGET_FILE:nativekit_ui_public_renderer_smoke_test> --stress)
        set_tests_properties(nativekit_ui_public_renderer_smoke nativekit_ui_stress PROPERTIES
            LABELS "graphics;ui"
            TIMEOUT 45
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
    endif()
    if(NKUI_BACKEND_XVFB_RUN AND TARGET nativekit_ui_session_render_smoke_test)
        add_test(NAME nativekit_ui_session_render_smoke
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
                $<TARGET_FILE:nativekit_ui_session_render_smoke_test>)
        add_test(NAME nativekit_ui_moving_rows
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_session_render_smoke_test>)
        set_tests_properties(nativekit_ui_moving_rows PROPERTIES
            LABELS "graphics;ui" TIMEOUT 45
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1;NKUI_MOVING_ROWS_TEST_ONLY=1")
        # What the renderer keeps between frames, checked under render verification against what it makes afresh.
        add_test(NAME nativekit_ui_kept_draws
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_session_render_smoke_test>)
        set_tests_properties(nativekit_ui_kept_draws PROPERTIES
            LABELS "graphics;ui" TIMEOUT 60
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1;NKUI_KEPT_DRAW_TEST_ONLY=1;HAXEON_UI_VERIFY_RENDER=1")
        set_tests_properties(nativekit_ui_session_render_smoke PROPERTIES
            LABELS "graphics;ui"
            TIMEOUT 45
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
    endif()
    if(TARGET nativekit_ui_session_render_smoke_test)
        if(WIN32 AND NOT CMAKE_CROSSCOMPILING)
            add_test(NAME nativekit_ui_composite_frame
                COMMAND nativekit_ui_session_render_smoke_test --composite-only)
        elseif(UNIX AND NOT APPLE AND NKUI_BACKEND_XVFB_RUN)
            add_test(NAME nativekit_ui_composite_frame
                COMMAND ${NKUI_BACKEND_XVFB_RUN} -a
                    $<TARGET_FILE:nativekit_ui_session_render_smoke_test> --composite-only)
            set_tests_properties(nativekit_ui_composite_frame PROPERTIES
                ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
        endif()
        if(TEST nativekit_ui_composite_frame)
            set_tests_properties(nativekit_ui_composite_frame PROPERTIES LABELS "graphics;ui" TIMEOUT 45)
        endif()
    endif()
    foreach(target IN ITEMS
        nativekit_ui_backend_smoke_test
        nativekit_ui_display_list_test
        nativekit_ui_image_pixels_test
        nativekit_ui_nanovg_recorder_test
        nativekit_ui_nanovg_path_test
        nativekit_ui_text_engine_test
        nativekit_ui_system_fonts_test
        nativekit_ui_compositor_test
        nativekit_ui_frame_resources_test
        nativekit_ui_layout_render_compiler_test
        nativekit_ui_layout_session_test
        nativekit_ui_public_renderer_smoke_test
        nativekit_ui_path_cache_retention_test
        nativekit_ui_session_render_smoke_test)
        if(TARGET ${target})
            target_compile_features(${target} PRIVATE cxx_std_20)
        endif()
    endforeach()
    if(NK_ENABLE_SANITIZERS AND CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
        foreach(target IN ITEMS
            nativekit_ui_layout_session_test)
            if(TARGET ${target})
                target_compile_options(${target} PRIVATE
                    -fsanitize=address,undefined -fno-omit-frame-pointer)
                target_link_options(${target} PRIVATE -fsanitize=address,undefined)
            endif()
        endforeach()
    endif()
    # Windows finds DLLs on PATH, and NativeKit's DLLs build into their own directory; without it a test does not
    # fail, it waits on a "nativekit.dll was not found" dialog.
    if(WIN32 AND NK_BUILD_SHARED AND CMAKE_VERSION VERSION_GREATER_EQUAL 3.22)
        get_property(nkui_tests DIRECTORY PROPERTY TESTS)
        set_tests_properties(${nkui_tests} PROPERTIES ENVIRONMENT_MODIFICATION
            "PATH=path_list_prepend:$<TARGET_FILE_DIR:NativeKit::nativekit>;PATH=path_list_prepend:$<TARGET_FILE_DIR:NativeKit::gpu>")
    endif()
endif()

# Capture the compiler checkout in the build cache so CTest and custom
# targets keep using the same Haxeon branch across reconfigures.
set(NKUI_HAXEON_DIR "$ENV{HAXEON_DIR}" CACHE PATH
    "Haxeon checkout used to compile the NativeKit UI sources")
if(NOT NKUI_HAXEON_DIR)
    set(NKUI_HAXEON_DIR "${NKUI_PACKAGE_DIR}/../.." CACHE PATH
        "Haxeon checkout used to compile the NativeKit UI sources" FORCE)
endif()
# The Haxeon programs the native tests run, each compiled once per build of this tree by the Haxeon CLI from its
# own manifest (the CLI caches the compile, so an unchanged program costs a couple of seconds), on every desktop
# host, into this tree: nothing is written beside their sources. The tests run those modules on the checkout's VM
# against this tree's libraries and build nothing themselves; a fixture test builds each program first.
if(WIN32)
    set(NKUI_HAXEON_CLI "${NKUI_HAXEON_DIR}/scripts/haxeon.cmd")
else()
    set(NKUI_HAXEON_CLI "${NKUI_HAXEON_DIR}/scripts/haxeon")
endif()
if(NOT EMSCRIPTEN AND NOT ANDROID AND NOT IOS AND EXISTS "${NKUI_HAXEON_CLI}")
    if(NK_BUILD_TESTS)
        set(NKUI_HASHLINK "${NKUI_HAXEON_DIR}/out/sdk/bin/hl${CMAKE_EXECUTABLE_SUFFIX}")
        # The libraries a module loads, wherever each platform's build puts them (Windows keeps NativeKit's DLLs
        # in bin), ahead of whatever the environment had when this tree was configured.
        set(NKUI_PROGRAM_LIBRARY_DIRS "$<TARGET_FILE_DIR:nativekit_ui>" "$<TARGET_FILE_DIR:nativekit>"
            "$<TARGET_FILE_DIR:nativekit_gpu>" "${NKUI_HAXEON_DIR}/out" "${NKUI_HAXEON_DIR}/out/sdk/bin")
        if(WIN32)
            set(NKUI_PROGRAM_LIBRARY_VARIABLE PATH)
        elseif(APPLE)
            set(NKUI_PROGRAM_LIBRARY_VARIABLE DYLD_LIBRARY_PATH)
        else()
            set(NKUI_PROGRAM_LIBRARY_VARIABLE LD_LIBRARY_PATH)
        endif()
        set(NKUI_PROGRAM_INHERITED "$ENV{${NKUI_PROGRAM_LIBRARY_VARIABLE}}")
        if(WIN32)
            # A semicolon inside one ENVIRONMENT entry is escaped.
            list(APPEND NKUI_PROGRAM_LIBRARY_DIRS ${NKUI_PROGRAM_INHERITED})
            list(JOIN NKUI_PROGRAM_LIBRARY_DIRS "\;" NKUI_PROGRAM_LIBRARY_PATH)
        else()
            if(NKUI_PROGRAM_INHERITED)
                list(APPEND NKUI_PROGRAM_LIBRARY_DIRS "${NKUI_PROGRAM_INHERITED}")
            endif()
            list(JOIN NKUI_PROGRAM_LIBRARY_DIRS ":" NKUI_PROGRAM_LIBRARY_PATH)
        endif()
        set(NKUI_FONT_DATA "${NKUI_PACKAGE_DIR}/native/vendor/skribidi/example/data")
        set(NKUI_PROGRAM_ENVIRONMENT
            "${NKUI_PROGRAM_LIBRARY_VARIABLE}=${NKUI_PROGRAM_LIBRARY_PATH}"
            "NKUI_TEST_FONT_PATH=${NKUI_FONT_DATA}/IBMPlexSans-Regular.ttf"
            "NKUI_TEST_EMOJI_FONT_PATH=${NKUI_FONT_DATA}/NotoEmoji-Regular.ttf"
            "NKUI_COLOR_FONT_PATH=${NKUI_FONT_DATA}/NotoColorEmoji-Regular.ttf"
            "NKUI_TEST_IMAGE_PATH=${NKUI_NATIVEKIT_DIR}/vendor/sokol/assets/logo_s_small.png"
            "NKUI_SHOWCASE_IMAGE_PATH=${NKUI_NATIVEKIT_DIR}/vendor/sokol/assets/logo_s_large.png")
        # Linux runs windows on a virtual X server, with software GL; the other desktops open real windows.
        set(NKUI_PROGRAM_LAUNCHER)
        if(NOT WIN32 AND NOT APPLE)
            find_program(NKUI_XVFB_RUN xvfb-run)
            if(NKUI_XVFB_RUN)
                set(NKUI_PROGRAM_LAUNCHER "${NKUI_XVFB_RUN}" -a)
            endif()
            list(APPEND NKUI_PROGRAM_ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
        endif()
        # Without a virtual X server per test, the programs' windows share the desktop. They then run one at a time:
        # macOS gives a window another covers no frames, and a test that starts covers the windows of one running.
        set(NKUI_PROGRAM_SHARED_DESKTOP TRUE)
        if(NKUI_PROGRAM_LAUNCHER)
            set(NKUI_PROGRAM_SHARED_DESKTOP FALSE)
        endif()
    endif()

    # The CLI's launcher first builds the CLI itself, in the checkout's own native build; two compiles doing that at
    # once share that build directory and collide (Windows reports the Ninja lock). This target brings the CLI up to
    # date once, and every program then runs it with HAXEON_NATIVE_READY=1, so programs compile in parallel safely.
    add_custom_target(nativekit_ui_haxeon_cli
        COMMAND "${NKUI_HAXEON_CLI}" --version
        WORKING_DIRECTORY "${NKUI_HAXEON_DIR}"
        USES_TERMINAL)
    # Every program, which the tests' one fixture builds: one build of this tree at a time.
    add_custom_target(nativekit_ui_haxeon_programs)

    # A target compiling the project in `project` to <target>.hl in this tree.
    function(nkui_haxeon_program target project)
        set(module "${CMAKE_BINARY_DIR}/${target}.hl")
        add_custom_target(${target}
            COMMAND "${CMAKE_COMMAND}" -E env HAXEON_NATIVE_READY=1
                "${NKUI_HAXEON_CLI}" build --project "${project}" --compiler-only
                --build-dir "${CMAKE_BINARY_DIR}/${target}-build" --output "${module}"
            BYPRODUCTS "${module}"
            WORKING_DIRECTORY "${NKUI_HAXEON_DIR}")
        add_dependencies(${target} nativekit_ui nativekit_ui_haxeon_cli)
        add_dependencies(nativekit_ui_haxeon_programs ${target})
        set_property(GLOBAL APPEND PROPERTY NKUI_HAXEON_PROGRAM_PROJECTS "${project}")
        set_property(GLOBAL APPEND PROPERTY NKUI_HAXEON_PROGRAM_TARGETS ${target})
    endfunction()

    # A test running <program>.hl with the arguments after `timeout`.
    function(nkui_haxeon_test name program labels timeout)
        add_test(NAME ${name}
            COMMAND ${NKUI_PROGRAM_LAUNCHER} "${NKUI_HASHLINK}" "${CMAKE_BINARY_DIR}/${program}.hl" ${ARGN}
            WORKING_DIRECTORY "${NKUI_HAXEON_DIR}/out")
        set_tests_properties(${name} PROPERTIES
            LABELS "${labels}"
            TIMEOUT ${timeout}
            FIXTURES_REQUIRED nkui_haxeon_programs
            ENVIRONMENT "${NKUI_PROGRAM_ENVIRONMENT}")
        if(NKUI_PROGRAM_SHARED_DESKTOP)
            set_tests_properties(${name} PROPERTIES RESOURCE_LOCK nkui_desktop)
        endif()
        set_property(GLOBAL APPEND PROPERTY NKUI_HAXEON_TESTED_PROGRAMS ${program})
        set_property(GLOBAL PROPERTY NKUI_HAXEON_TEST_COMMAND_${name} ${program} ${ARGN})
    endfunction()

    # The program test `name` again, as configured so far, with GTK rendering on NativeKit's render thread: the
    # threaded frame path the other desktops and the phones ship (src/linux/gtk_render_thread.hpp in NativeKit). Only
    # where each test has its own X server.
    function(nkui_haxeon_render_thread_test name)
        if(NKUI_PROGRAM_SHARED_DESKTOP OR WIN32 OR APPLE)
            return()
        endif()
        get_property(command GLOBAL PROPERTY NKUI_HAXEON_TEST_COMMAND_${name})
        list(POP_FRONT command program)
        add_test(NAME ${name}_render_thread
            COMMAND ${NKUI_PROGRAM_LAUNCHER} "${NKUI_HASHLINK}" "${CMAKE_BINARY_DIR}/${program}.hl" ${command}
            WORKING_DIRECTORY "${NKUI_HAXEON_DIR}/out")
        foreach(property LABELS TIMEOUT FIXTURES_REQUIRED ENVIRONMENT FAIL_REGULAR_EXPRESSION)
            get_test_property(${name} ${property} value)
            if(NOT value STREQUAL "NOTFOUND")
                set_tests_properties(${name}_render_thread PROPERTIES ${property} "${value}")
            endif()
        endforeach()
        set_property(TEST ${name}_render_thread APPEND PROPERTY ENVIRONMENT "NK_GTK_RENDER_THREAD=1")
        set_property(TEST ${name}_render_thread APPEND PROPERTY LABELS render-thread)
    endfunction()

    nkui_haxeon_program(nativekit_ui_framework_tests "${NKUI_PACKAGE_DIR}/tests/haxeon")
    nkui_haxeon_program(nativekit_ui_tree_hover_tests "${NKUI_PACKAGE_DIR}/tests/tree-hover")
    nkui_haxeon_program(nativekit_ui_tree_selection_tests "${NKUI_PACKAGE_DIR}/tests/tree-selection")
    nkui_haxeon_program(nativekit_ui_key_chord_tests "${NKUI_PACKAGE_DIR}/tests/key-chords")
    nkui_haxeon_program(nativekit_ui_combobox_tests "${NKUI_PACKAGE_DIR}/tests/combobox")
    nkui_haxeon_program(nativekit_ui_search_picker_tests "${NKUI_PACKAGE_DIR}/tests/search-picker")
    nkui_haxeon_program(nativekit_ui_settings_tests "${NKUI_PACKAGE_DIR}/tests/settings")
    nkui_haxeon_program(nativekit_ui_activation_tests "${NKUI_PACKAGE_DIR}/tests/activation")
    nkui_haxeon_program(nativekit_ui_restyle_in_place_tests "${NKUI_PACKAGE_DIR}/tests/restyle-in-place")
    nkui_haxeon_program(nativekit_ui_tooltip_content_tests "${NKUI_PACKAGE_DIR}/tests/tooltip-content")
    nkui_haxeon_program(nativekit_ui_accessibility_updates_tests "${NKUI_PACKAGE_DIR}/tests/accessibility-updates")
    nkui_haxeon_program(nativekit_ui_editor_resize_tests "${NKUI_PACKAGE_DIR}/tests/editor-resize")
    nkui_haxeon_program(nativekit_ui_focus_feedback_tests "${NKUI_PACKAGE_DIR}/tests/focus-feedback")
    nkui_haxeon_program(nativekit_ui_key_scope_tests "${NKUI_PACKAGE_DIR}/tests/key-scope")
    nkui_haxeon_program(nativekit_ui_layout_defaults_tests "${NKUI_PACKAGE_DIR}/tests/layout-defaults")
    nkui_haxeon_program(nativekit_ui_live_ui_hooks_tests "${NKUI_PACKAGE_DIR}/tests/live-ui-hooks")
    nkui_haxeon_program(nativekit_ui_properties_tests "${NKUI_PACKAGE_DIR}/tests/properties")
    nkui_haxeon_program(nativekit_ui_tree_expansion_tests "${NKUI_PACKAGE_DIR}/tests/tree-expansion")
    nkui_haxeon_program(nativekit_ui_virtual_scroll_tests "${NKUI_PACKAGE_DIR}/tests/virtual-scroll")
    nkui_haxeon_program(nativekit_ui_window_focus_tests "${NKUI_PACKAGE_DIR}/tests/window-focus")
    nkui_haxeon_program(nativekit_ui_frame_allocations_tests "${NKUI_PACKAGE_DIR}/tests/frame-allocations")
    nkui_haxeon_program(nativekit_ui_virtual_list_bench "${NKUI_PACKAGE_DIR}/bench")
    # The cube producer the showcase's Graphics Lab draws is an example source of nativekit_ui.
    if(NK_BUILD_EXAMPLES)
        nkui_haxeon_program(nativekit_ui_showcase "${NKUI_PACKAGE_DIR}/examples/ui_showcase")
    endif()
    # The modules load NativeKit and NativeKit UI as shared libraries, which only a shared build has.
    if(NK_BUILD_TESTS AND NK_BUILD_SHARED)
        add_test(NAME nativekit_ui_haxeon_programs_build
            COMMAND "${CMAKE_COMMAND}" --build "${CMAKE_BINARY_DIR}" --target nativekit_ui_haxeon_programs)
        set_tests_properties(nativekit_ui_haxeon_programs_build PROPERTIES
            LABELS "ui;haxe;showcase"
            TIMEOUT 1800
            FIXTURES_SETUP nkui_haxeon_programs)
        nkui_haxeon_test(nativekit_ui_framework_smoke nativekit_ui_framework_tests "ui;haxe;framework" 120)
        nkui_haxeon_render_thread_test(nativekit_ui_framework_smoke)
        nkui_haxeon_test(nativekit_ui_tree_hover nativekit_ui_tree_hover_tests "ui;haxe;framework;performance" 120)
        nkui_haxeon_test(nativekit_ui_tree_selection nativekit_ui_tree_selection_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_key_chords nativekit_ui_key_chord_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_combobox nativekit_ui_combobox_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_search_picker nativekit_ui_search_picker_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_settings nativekit_ui_settings_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_activation nativekit_ui_activation_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_restyle_in_place nativekit_ui_restyle_in_place_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_tooltip_content nativekit_ui_tooltip_content_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_accessibility_updates nativekit_ui_accessibility_updates_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_editor_resize nativekit_ui_editor_resize_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_focus_feedback nativekit_ui_focus_feedback_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_key_scope nativekit_ui_key_scope_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_layout_defaults nativekit_ui_layout_defaults_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_live_ui_hooks nativekit_ui_live_ui_hooks_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_properties nativekit_ui_properties_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_tree_expansion nativekit_ui_tree_expansion_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_virtual_scroll nativekit_ui_virtual_scroll_tests "ui;haxe;framework" 120)
        nkui_haxeon_test(nativekit_ui_window_focus nativekit_ui_window_focus_tests "ui;haxe;framework" 120)
        # An unchanged frame allocates nothing, and a frame changing one row stays under a budget whatever the page size.
        nkui_haxeon_test(nativekit_ui_frame_allocations nativekit_ui_frame_allocations_tests "ui;haxe;framework;performance" 120)
        # Prints the virtual collections' timings, and fails when a window builds more than its overscan bound or a kept
        # frame is not reused.
        nkui_haxeon_test(nativekit_ui_virtual_list_bench nativekit_ui_virtual_list_bench "ui;haxe;performance" 300)
        if(NK_BUILD_EXAMPLES)
            nkui_haxeon_test(nativekit_ui_explorer_smoke nativekit_ui_showcase "ui;haxe;showcase;smoke" 60
                --ui-smoke-test)
            nkui_haxeon_render_thread_test(nativekit_ui_explorer_smoke)
            nkui_haxeon_test(nativekit_ui_window_chrome nativekit_ui_showcase "graphics;ui;showcase;window-chrome" 60
                --ui-window-chrome-test)
            nkui_haxeon_test(nativekit_ui_showcase_static nativekit_ui_showcase "graphics;ui;showcase;visual" 60
                --static-frame --stats)
            # Scrolling the lists page with every frame's retained build, layout and render checked against full ones:
            # guards scroll retention and the render compiler's segment and mesh reuse.
            nkui_haxeon_test(nativekit_ui_scroll_verified nativekit_ui_showcase "graphics;ui;showcase;scroll" 120
                --ui-scroll-measure)
            set_property(TEST nativekit_ui_scroll_verified APPEND PROPERTY ENVIRONMENT
                "HAXEON_UI_VERIFY_LAYOUT=1" "HAXEON_UI_VERIFY_RENDER=1" "HAXEON_UI_VERIFY_RETENTION=1")
            nkui_haxeon_render_thread_test(nativekit_ui_scroll_verified)
            # A seeded random walk of real input over the explorer, every retained frame checked against a full one, and
            # what the renderer holds compared between two settled checkpoints (testing/ExplorerSoak.hx).
            nkui_haxeon_test(nativekit_ui_explorer_soak nativekit_ui_showcase "graphics;ui;showcase;soak" 300
                --ui-soak=1000)
            set_property(TEST nativekit_ui_explorer_soak APPEND PROPERTY ENVIRONMENT
                "HAXEON_UI_VERIFY_LAYOUT=1" "HAXEON_UI_VERIFY_RENDER=1" "HAXEON_UI_VERIFY_RETENTION=1"
                "HL_GC_CENSUS_TOP=100000")
            # After the walk the soak releases the UI and prints a census of what is alive (ExplorerSoak.releaseCheck); a
            # render or layout node in it is something kept for the released tree, which a live patch would trip on.
            set_property(TEST nativekit_ui_explorer_soak PROPERTY FAIL_REGULAR_EXPRESSION
                "census released type [^\n]*  haxeon\\.ui\\.(core\\.RenderNode|LayoutNode)[\n]")
        endif()
        # A test project with no program and test here is never built or run, and nothing notices: nine went stale that
        # way, and the bench too. Every project under tests/ and bench/ must run.
        file(GLOB NKUI_TEST_MANIFESTS "${NKUI_PACKAGE_DIR}/tests/*/haxeon.json" "${NKUI_PACKAGE_DIR}/bench/haxeon.json")
        get_property(NKUI_PROGRAM_PROJECTS GLOBAL PROPERTY NKUI_HAXEON_PROGRAM_PROJECTS)
        get_property(NKUI_PROGRAM_TARGETS GLOBAL PROPERTY NKUI_HAXEON_PROGRAM_TARGETS)
        get_property(NKUI_TESTED_PROGRAMS GLOBAL PROPERTY NKUI_HAXEON_TESTED_PROGRAMS)
        set(NKUI_UNRUN_TEST_PROJECTS)
        foreach(NKUI_TEST_MANIFEST IN LISTS NKUI_TEST_MANIFESTS)
            get_filename_component(NKUI_TEST_PROJECT "${NKUI_TEST_MANIFEST}" DIRECTORY)
            list(FIND NKUI_PROGRAM_PROJECTS "${NKUI_TEST_PROJECT}" NKUI_PROGRAM_INDEX)
            set(NKUI_TEST_PROJECT_RUNS FALSE)
            if(NKUI_PROGRAM_INDEX GREATER -1)
                list(GET NKUI_PROGRAM_TARGETS ${NKUI_PROGRAM_INDEX} NKUI_PROGRAM_TARGET)
                if(NKUI_PROGRAM_TARGET IN_LIST NKUI_TESTED_PROGRAMS)
                    set(NKUI_TEST_PROJECT_RUNS TRUE)
                endif()
            endif()
            if(NOT NKUI_TEST_PROJECT_RUNS)
                file(RELATIVE_PATH NKUI_TEST_PROJECT_NAME "${NKUI_PACKAGE_DIR}" "${NKUI_TEST_PROJECT}")
                list(APPEND NKUI_UNRUN_TEST_PROJECTS "${NKUI_TEST_PROJECT_NAME}")
            endif()
        endforeach()
        if(NKUI_UNRUN_TEST_PROJECTS)
            list(JOIN NKUI_UNRUN_TEST_PROJECTS ", " NKUI_UNRUN_TEST_PROJECTS)
            message(FATAL_ERROR "UI test projects with no nkui_haxeon_program and nkui_haxeon_test: "
                "${NKUI_UNRUN_TEST_PROJECTS}")
        endif()
    endif()
endif()

if(NK_BUILD_EXAMPLES)
    target_sources(nativekit_ui PRIVATE src/render/cube_surface_producer.cpp)
    target_compile_definitions(nativekit_ui PRIVATE NKUI_ENABLE_SHOWCASE_PRODUCER=1)
    add_executable(nativekit_ui_c_api examples/ui_c_api/showcase.cpp)
    set(NKUI_C_API_FONT_PATH
        "${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_compile_definitions(nativekit_ui_c_api PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_C_API_FONT_PATH}")
    target_link_libraries(nativekit_ui_c_api PRIVATE NativeKit::ui NativeKit::nativekit
        NativeKit::gpu)
    if(EMSCRIPTEN)
        add_custom_command(TARGET nativekit_ui_c_api POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E make_directory
                "$<TARGET_FILE_DIR:nativekit_ui_c_api>/assets"
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                "${NKUI_C_API_FONT_PATH}"
                "$<TARGET_FILE_DIR:nativekit_ui_c_api>/assets/IBMPlexSans-Regular.ttf"
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                "${CMAKE_CURRENT_SOURCE_DIR}/examples/ui_c_api/web_shell.html"
                "$<TARGET_FILE_DIR:nativekit_ui_c_api>/nativekit_ui_c_api.html"
            COMMENT "Copying NativeKit UI browser host")
    endif()
    if(NK_BUILD_TESTS)
        find_program(NKUI_C_API_XVFB_RUN xvfb-run)
        if(NKUI_C_API_XVFB_RUN)
            add_test(NAME nativekit_ui_c_api_smoke
                COMMAND ${NKUI_C_API_XVFB_RUN} -a
                    $<TARGET_FILE:nativekit_ui_c_api> --smoke-test)
            set_tests_properties(nativekit_ui_c_api_smoke PROPERTIES
                LABELS "graphics;ui;abi"
                TIMEOUT 15
                ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
        endif()
    endif()

    set(NKUI_HAXEON_HAXE_BIN "$ENV{NATIVEKIT_HAXE_BIN}")
    if(NOT NKUI_HAXEON_HAXE_BIN)
        set(NKUI_HAXEON_HAXE_BIN "${NKUI_HAXEON_DIR}/.tools/haxe/haxe")
    endif()
    if(EXISTS "${NKUI_HAXEON_HAXE_BIN}")
        file(GLOB_RECURSE NKUI_HAXEON_DEPS CONFIGURE_DEPENDS
            "${NKUI_HAXEON_DIR}/src/*.hx"
            "${NKUI_HAXEON_DIR}/lib/haxeon-io/*.hx"
            "${NKUI_HAXEON_DIR}/stdlib/*.hx")

        if(EMSCRIPTEN)
            option(NKUI_HAXEON_SELF_HOSTED
                "Build the browser guest with a precompiled Haxeon compiler"
                "$ENV{NATIVEKIT_HAXEON_SELF_HOSTED}")
            set(NKUI_HAXEON_COMPILER_MODULE "$ENV{NATIVEKIT_HAXEON_COMPILER_MODULE}" CACHE FILEPATH
                "Precompiled Haxeon compiler used for the browser guest")
            if(NOT NKUI_HAXEON_COMPILER_MODULE)
                set(NKUI_HAXEON_COMPILER_MODULE "${NKUI_HAXEON_DIR}/bootstrap/compiler.hl" CACHE FILEPATH
                    "Precompiled Haxeon compiler used for the browser guest" FORCE)
            endif()
            set(NKUI_HAXEON_SELF_HOSTED_VALUE 0)
            set(NKUI_HAXEON_COMPILER_DEPS "${NKUI_HAXEON_HAXE_BIN}")
            if(NKUI_HAXEON_SELF_HOSTED)
                set(NKUI_HAXEON_SELF_HOSTED_VALUE 1)
                set(NKUI_HAXEON_COMPILER_DEPS "${NKUI_HAXEON_COMPILER_MODULE}")
            endif()
            option(NKUI_HAXEON_SUBSET_FONTS
                "Subset Haxeon showcase fonts to glyphs used by the showcase"
                ON)
            set(NKUI_HAXEON_TARGET "wasm32" CACHE STRING
                "Haxeon WebAssembly target used by the browser UI Explorer guest")
            set_property(CACHE NKUI_HAXEON_TARGET PROPERTY STRINGS wasm32 wasm-gc)
            if(NOT NKUI_HAXEON_TARGET STREQUAL "wasm32" AND
               NOT NKUI_HAXEON_TARGET STREQUAL "wasm-gc")
                message(FATAL_ERROR
                    "Unsupported NKUI_HAXEON_TARGET=${NKUI_HAXEON_TARGET}; expected wasm32 or wasm-gc")
            endif()
            set(NKUI_HAXEON_EXCEPTION_MODE "legacy" CACHE STRING
                "Wasm exception encoding used by the browser UI Explorer guest")
            set_property(CACHE NKUI_HAXEON_EXCEPTION_MODE PROPERTY STRINGS legacy try-table)
            if(NOT NKUI_HAXEON_EXCEPTION_MODE STREQUAL "legacy" AND
               NOT NKUI_HAXEON_EXCEPTION_MODE STREQUAL "try-table")
                message(FATAL_ERROR
                    "Unsupported NKUI_HAXEON_EXCEPTION_MODE=${NKUI_HAXEON_EXCEPTION_MODE}; expected legacy or try-table")
            endif()
            option(NKUI_HAXEON_MEMORY_STATS
                "Export Haxeon guest allocator counters for Wasm benchmark profiling" OFF)
            if(NKUI_HAXEON_MEMORY_STATS AND NKUI_HAXEON_TARGET STREQUAL "wasm-gc")
                message(FATAL_ERROR
                    "NKUI_HAXEON_MEMORY_STATS is currently supported only with NKUI_HAXEON_TARGET=wasm32")
            endif()
            option(NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT
                "Count Wasm GC struct.new and array.new operations in the Haxeon guest" OFF)
            if(NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT AND NOT NKUI_HAXEON_TARGET STREQUAL "wasm-gc")
                message(FATAL_ERROR
                    "NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT requires NKUI_HAXEON_TARGET=wasm-gc")
            endif()
            file(GLOB_RECURSE NKUI_HAXEON_GUEST_HX_DEPS CONFIGURE_DEPENDS
                "${NKUI_PACKAGE_DIR}/examples/ui_showcase/*.hx"
                "${NKUI_PACKAGE_DIR}/src/haxeon/ui/*.hx"
                "${NKUI_HAXEON_DIR}/packages/platform/src/haxeon/platform/*.hx"
                "${NKUI_HAXEON_DIR}/packages/gpu/src/haxeon/gpu/*.hx"
                "${NKUI_HAXEON_DIR}/packages/editor/src/haxeon/editor/*.hx")
            set(NKUI_HAXEON_MEMORY_CONTRACT_VERSION 1)
            set(NKUI_HAXEON_WASM_PAGE_SIZE 65536)
            set(NKUI_HAXEON_HOST_HEAP_BASE 0)
            set(NKUI_HAXEON_HOST_HEAP_LIMIT ${NK_WASM_HOST_HEAP_LIMIT})
            set(NKUI_HAXEON_GUEST_MEMORY_BASE ${NKUI_HAXEON_HOST_HEAP_LIMIT})
            set(NKUI_HAXEON_GUEST_MEMORY_LIMIT 268435456)
            set(NKUI_HAXEON_MEMORY_LIMIT ${NKUI_HAXEON_GUEST_MEMORY_LIMIT})
            set(NKUI_HAXEON_MEMORY_CONTRACT
                "${CMAKE_CURRENT_BINARY_DIR}/nativekit_haxeon_memory_contract.json")
            configure_file(
                "${CMAKE_CURRENT_SOURCE_DIR}/cmake/wasm_memory_contract.json.in"
                "${NKUI_HAXEON_MEMORY_CONTRACT}" @ONLY)
            set(NKUI_HAXEON_MEMORY_CONTRACT_HEADER
                "${CMAKE_CURRENT_BINARY_DIR}/nativekit_haxeon_memory_contract.h")
            configure_file(
                "${CMAKE_CURRENT_SOURCE_DIR}/cmake/wasm_memory_contract.h.in"
                "${NKUI_HAXEON_MEMORY_CONTRACT_HEADER}" @ONLY)
            string(REPLACE "-" "_" NKUI_HAXEON_TARGET_FILE "${NKUI_HAXEON_TARGET}")
            set(NKUI_HAXEON_GUEST_WASM
                "${CMAKE_CURRENT_BINARY_DIR}/nativekit_ui_showcase_${NKUI_HAXEON_TARGET_FILE}.wasm")
            set(NKUI_HAXEON_MEMORY_STATS_VALUE 0)
            if(NKUI_HAXEON_MEMORY_STATS)
                set(NKUI_HAXEON_MEMORY_STATS_VALUE 1)
            endif()
            set(NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT_VALUE 0)
            if(NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT)
                set(NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT_VALUE 1)
            endif()
            add_custom_command(OUTPUT "${NKUI_HAXEON_GUEST_WASM}"
                COMMAND ${CMAKE_COMMAND} -E env
                    "NATIVEKIT_WASM_BUILD_DIR=${CMAKE_CURRENT_BINARY_DIR}"
                    "HAXEON_DIR=${NKUI_HAXEON_DIR}"
                    "NATIVEKIT_HAXE_BIN=${NKUI_HAXEON_HAXE_BIN}"
                    "NATIVEKIT_HAXEON_SELF_HOSTED=${NKUI_HAXEON_SELF_HOSTED_VALUE}"
                    "NATIVEKIT_HAXEON_COMPILER_MODULE=${NKUI_HAXEON_COMPILER_MODULE}"
                    "NATIVEKIT_HAXEON_TARGET=${NKUI_HAXEON_TARGET}"
                    "NATIVEKIT_HAXEON_EXCEPTION_MODE=${NKUI_HAXEON_EXCEPTION_MODE}"
                    "NATIVEKIT_HAXEON_MEMORY_CONTRACT=${NKUI_HAXEON_MEMORY_CONTRACT}"
                    "NATIVEKIT_HAXEON_MEMORY_STATS=${NKUI_HAXEON_MEMORY_STATS_VALUE}"
                    "NATIVEKIT_HAXEON_WASM_GC_ALLOCATION_COUNT=${NKUI_HAXEON_WASM_GC_ALLOCATION_COUNT_VALUE}"
                    "${NKUI_PACKAGE_DIR}/tools/showcase-wasm.sh"
                DEPENDS
                    "${NKUI_PACKAGE_DIR}/tools/showcase-wasm.sh"
                    "${NKUI_HAXEON_MEMORY_CONTRACT}"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui-browser.hxi"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui.hxi"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui-showcase.hxi"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui-showcase.hxmap"
                    "${NKUI_HAXEON_DIR}/common.hxml"
                    "${NKUI_HAXEON_DIR}/packages/platform/bindings/nativekit.hxi"
                    "${NKUI_HAXEON_DIR}/packages/platform/bindings/nativekit-net.hxi"
                    "${NKUI_HAXEON_DIR}/packages/platform/bindings/nativekit-net.hxmap"
                    "${NKUI_HAXEON_DIR}/packages/gpu/bindings/nativekit-gpu.hxi"
                    "${NKUI_HAXEON_DIR}/packages/gpu/bindings/nativekit-gpu.hxmap"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui.hxmap"
                    "${NKUI_HAXEON_DIR}/packages/platform/bindings/nativekit.hxmap"
                    ${NKUI_HAXEON_GUEST_HX_DEPS}
                    ${NKUI_HAXEON_DEPS}
                    ${NKUI_HAXEON_COMPILER_DEPS}
                WORKING_DIRECTORY "${NKUI_NATIVEKIT_DIR}"
                USES_TERMINAL)
            add_custom_target(nativekit_ui_haxeon_guest
                DEPENDS "${NKUI_HAXEON_GUEST_WASM}")

            add_executable(nativekit_ui_haxeon
                examples/ui_haxeon/host.cpp
                src/platform/wasm/haxeon_memory_contract.cpp)
            target_include_directories(nativekit_ui_haxeon PRIVATE
                "${CMAKE_CURRENT_BINARY_DIR}" "${NKUI_NATIVEKIT_DIR}/src")
            target_link_libraries(nativekit_ui_haxeon PRIVATE NativeKit::ui NativeKit::nativekit
                NativeKit::wasm_host_allocator)
            set(NKUI_HAXEON_FONT_DIR "${NKUI_VENDOR_DIR}/skribidi/example/data")
            set(NKUI_HAXEON_FONT_PATHS
                "${NKUI_HAXEON_FONT_DIR}/IBMPlexSansArabic-Regular.ttf"
                "${NKUI_HAXEON_FONT_DIR}/IBMPlexSansHebrew-Regular.ttf"
                "${NKUI_HAXEON_FONT_DIR}/IBMPlexSansJP-Regular.ttf"
                "${NKUI_HAXEON_FONT_DIR}/NotoEmoji-Regular.ttf")
            if(NKUI_HAXEON_SUBSET_FONTS)
                find_package(Python3 COMPONENTS Interpreter REQUIRED)
                set(NKUI_HAXEON_FONT_ASSET_DIR
                    "${CMAKE_CURRENT_BINARY_DIR}/haxeon-fonts")
                set(NKUI_HAXEON_FONT_ASSET_PATHS)
                foreach(NKUI_HAXEON_FONT_PATH IN LISTS NKUI_HAXEON_FONT_PATHS)
                    get_filename_component(NKUI_HAXEON_FONT_NAME
                        "${NKUI_HAXEON_FONT_PATH}" NAME)
                    list(APPEND NKUI_HAXEON_FONT_ASSET_PATHS
                        "${NKUI_HAXEON_FONT_ASSET_DIR}/${NKUI_HAXEON_FONT_NAME}")
                endforeach()
                add_custom_command(OUTPUT ${NKUI_HAXEON_FONT_ASSET_PATHS}
                    COMMAND ${CMAKE_COMMAND} -E make_directory
                        "${NKUI_HAXEON_FONT_ASSET_DIR}"
                    COMMAND ${Python3_EXECUTABLE}
                        "${NKUI_PACKAGE_DIR}/tools/subset-showcase-fonts.py"
                        --source-dir "${NKUI_HAXEON_FONT_DIR}"
                        --showcase-dir "${NKUI_PACKAGE_DIR}/examples/ui_showcase"
                        --output-dir "${NKUI_HAXEON_FONT_ASSET_DIR}"
                    DEPENDS
                        "${NKUI_PACKAGE_DIR}/tools/subset-showcase-fonts.py"
                        ${NKUI_HAXEON_FONT_PATHS}
                        ${NKUI_HAXEON_GUEST_HX_DEPS}
                    COMMENT "Subsetting Haxeon showcase fonts"
                    VERBATIM)
                add_custom_target(nativekit_ui_haxeon_fonts
                    DEPENDS ${NKUI_HAXEON_FONT_ASSET_PATHS})
            else()
                set(NKUI_HAXEON_FONT_ASSET_DIR "${NKUI_HAXEON_FONT_DIR}")
                set(NKUI_HAXEON_FONT_ASSET_PATHS ${NKUI_HAXEON_FONT_PATHS})
                add_custom_target(nativekit_ui_haxeon_fonts)
            endif()
            add_dependencies(nativekit_ui_haxeon nativekit_ui_haxeon_fonts)
            # Derive native exports from the compiled guest so new UI calls cannot become runtime stubs.
            find_program(NKUI_NODE_EXECUTABLE node REQUIRED)
            set(NKUI_HAXEON_HOST_EXPORTS "${CMAKE_CURRENT_BINARY_DIR}/nativekit_ui_host_exports.json")
            option(NKUI_HAXEON_SDK_HOST "Export the browser SDK's UI bindings" OFF)
            if(NKUI_HAXEON_SDK_HOST)
                target_link_libraries(nativekit_ui_haxeon PRIVATE NativeKit::audio)
                set(NKUI_HAXEON_EXPORT_SOURCE "-")
                set(NKUI_HAXEON_HOST_INTERFACES
                    "${NKUI_HAXEON_DIR}/packages/platform/bindings/nativekit.hxi"
                    "${NKUI_HAXEON_DIR}/packages/platform/bindings/nativekit-net.hxi"
                    "${NKUI_HAXEON_DIR}/packages/gpu/bindings/nativekit-gpu.hxi"
                    "${NKUI_HAXEON_DIR}/packages/audio/bindings/nativekit-audio.hxi"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui.hxi"
                    "${NKUI_PACKAGE_DIR}/bindings/nativekit-ui-browser.hxi")
            else()
                set(NKUI_HAXEON_EXPORT_SOURCE "${NKUI_HAXEON_GUEST_WASM}")
                set(NKUI_HAXEON_EXPORT_DEPS "${NKUI_HAXEON_GUEST_WASM}")
            endif()
            add_custom_command(OUTPUT "${NKUI_HAXEON_HOST_EXPORTS}"
                COMMAND "${NKUI_NODE_EXECUTABLE}"
                    "${NKUI_PACKAGE_DIR}/tools/guest-host-exports.js"
                    "${NKUI_HAXEON_EXPORT_SOURCE}" "${NKUI_HAXEON_HOST_EXPORTS}" ${NKUI_HAXEON_HOST_INTERFACES}
                DEPENDS ${NKUI_HAXEON_EXPORT_DEPS} ${NKUI_HAXEON_HOST_INTERFACES}
                    "${NKUI_PACKAGE_DIR}/tools/guest-host-exports.js"
                VERBATIM)
            add_custom_target(nativekit_ui_haxeon_exports DEPENDS "${NKUI_HAXEON_HOST_EXPORTS}")
            add_dependencies(nativekit_ui_haxeon nativekit_ui_haxeon_exports)
            set_property(TARGET nativekit_ui_haxeon APPEND PROPERTY LINK_DEPENDS "${NKUI_HAXEON_HOST_EXPORTS}")
            target_link_options(nativekit_ui_haxeon PRIVATE
                "-sINITIAL_MEMORY=${NKUI_HAXEON_MEMORY_LIMIT}"
                "-sALLOW_MEMORY_GROWTH=0"
                "-sEXPORTED_FUNCTIONS=@${NKUI_HAXEON_HOST_EXPORTS}"
                # The page adds the guest's native callbacks to the function table.
                "-sEXPORTED_RUNTIME_METHODS=addFunction,removeFunction"
                "-sALLOW_TABLE_GROWTH=1"
                "-sNO_EXIT_RUNTIME=1")
            if(NOT NKUI_HAXEON_SDK_HOST)
                set(NKUI_HAXEON_ASSET_COMMANDS
                    COMMAND ${CMAKE_COMMAND} -E copy_if_different
                        "${NKUI_HAXEON_GUEST_WASM}"
                        "$<TARGET_FILE_DIR:nativekit_ui_haxeon>/nativekit_ui_haxeon_guest.wasm"
                    COMMAND ${CMAKE_COMMAND} -E copy_if_different
                        "${CMAKE_CURRENT_SOURCE_DIR}/examples/ui_haxeon/web_shell.html"
                        "$<TARGET_FILE_DIR:nativekit_ui_haxeon>/nativekit_ui_haxeon.html"
                    COMMAND ${CMAKE_COMMAND} -E copy_if_different
                        "${NKUI_HAXEON_DIR}/stdlib/haxeon/wasm/haxeon-host.js"
                        "$<TARGET_FILE_DIR:nativekit_ui_haxeon>/haxeon-host.js")
            endif()
            list(APPEND NKUI_HAXEON_ASSET_COMMANDS
                COMMAND ${CMAKE_COMMAND} -E make_directory
                    "$<TARGET_FILE_DIR:nativekit_ui_haxeon>/assets"
                COMMAND ${CMAKE_COMMAND} -E copy_if_different
                    ${NKUI_HAXEON_FONT_ASSET_PATHS}
                    "$<TARGET_FILE_DIR:nativekit_ui_haxeon>/assets")
            add_custom_target(nativekit_ui_haxeon_assets
                ${NKUI_HAXEON_ASSET_COMMANDS}
                DEPENDS
                    ${NKUI_HAXEON_EXPORT_DEPS}
                    ${NKUI_HAXEON_FONT_ASSET_PATHS}
                    "${CMAKE_CURRENT_SOURCE_DIR}/examples/ui_haxeon/web_shell.html"
                    "${NKUI_HAXEON_DIR}/stdlib/haxeon/wasm/haxeon-host.js"
                COMMENT "Copying NativeKit Haxeon browser host"
                VERBATIM)
            add_dependencies(nativekit_ui_haxeon nativekit_ui_haxeon_assets)
        endif()
    endif()
endif()

if(NOT EMSCRIPTEN)
    install(TARGETS nativekit_ui EXPORT NativeKitTargets
        RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
        LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
        ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR})
endif()
if(NOT EMSCRIPTEN AND NK_LIBRARY_TYPE STREQUAL "STATIC")
    set_target_properties(harfbuzz PROPERTIES EXPORT_NAME ui_harfbuzz)
    set_target_properties(nkui_sheenbidi PROPERTIES EXPORT_NAME ui_sheenbidi)
    set_target_properties(nkui_libunibreak PROPERTIES EXPORT_NAME ui_libunibreak)
    if(TARGET nkui_budouxc)
        set_target_properties(nkui_budouxc PROPERTIES EXPORT_NAME ui_budouxc)
    endif()
    set_target_properties(nkui_skribidi PROPERTIES EXPORT_NAME ui_skribidi)
    set_target_properties(nkui_nanovg_core PROPERTIES EXPORT_NAME ui_nanovg_core)
    set_target_properties(nkui_image_decode PROPERTIES EXPORT_NAME ui_image_decode)
    set(NKUI_INSTALL_TARGETS
        harfbuzz nkui_sheenbidi nkui_libunibreak nkui_skribidi nkui_nanovg_core nkui_image_decode)
    if(TARGET nkui_budouxc)
        list(APPEND NKUI_INSTALL_TARGETS nkui_budouxc)
    endif()
    install(TARGETS ${NKUI_INSTALL_TARGETS}
        EXPORT NativeKitTargets
        ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR})
endif()
install(DIRECTORY include/ DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
install(FILES
    "${NKUI_VENDOR_DIR}/skribidi/LICENSE"
    DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/NativeKit/UI/Skribidi)
install(FILES
    "${NKUI_VENDOR_DIR}/nanovg/LICENSE.txt"
    DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/NativeKit/UI/NanoVG)
install(FILES "${NKUI_VENDOR_DIR}/harfbuzz/COPYING"
    DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/NativeKit/UI/HarfBuzz)
install(FILES "${NKUI_VENDOR_DIR}/sheenbidi/LICENSE"
    DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/NativeKit/UI/SheenBidi)
install(FILES "${NKUI_VENDOR_DIR}/libunibreak/LICENCE"
    DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/NativeKit/UI/libunibreak)
install(FILES "${NKUI_VENDOR_DIR}/budouxc/LICENSE"
    DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/NativeKit/UI/BudouX-C)
