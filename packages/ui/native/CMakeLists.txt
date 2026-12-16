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
    set(NKUI_VENDOR_DIR "${NKUI_NATIVEKIT_DIR}/modules/canvas/vendor")
endif()

option(NKUI_ENABLE_SECTION_GC
    "Compile UI code into discardable sections and garbage-collect unused sections"
    ON)
option(NKUI_ENABLE_WEB_SIZE_OPTIMIZATION
    "Compile the NativeKit UI library for smaller Emscripten Release builds"
    ON)
option(NKUI_ENABLE_RELEASE_RENDER_VERIFICATION
    "Keep native render verification available in Release builds"
    OFF)
option(NKUI_ENABLE_BUDOUX
    "Enable Skribidi's language-specific BudouX word-break models"
    OFF)

# NativeKit::canvas comes from the canvas package when UIKit is built as a package: its targets in an app's graph
# (the runner adds it first) or its build in the shared native cache (find_package(NativeKitCanvasPackage)).
# Built on its own, for its tools and tests, UIKit adds NativeKit's canvas module directly with internals exported.
set(NKCANVAS_SOURCE_DIR "${NKUI_NATIVEKIT_DIR}/modules/canvas")
if(NOT TARGET NativeKit::canvas)
    find_package(NativeKitCanvasPackage CONFIG QUIET)
endif()
if(NOT TARGET NativeKit::canvas)
    set(NKCANVAS_EXPORT_INTERNALS ON CACHE BOOL "" FORCE)
    set(NKCANVAS_VENDOR_DIR "${NKUI_VENDOR_DIR}" CACHE PATH "" FORCE)
    set(NKCANVAS_ENABLE_SECTION_GC ${NKUI_ENABLE_SECTION_GC} CACHE BOOL "" FORCE)
    set(NKCANVAS_ENABLE_WEB_SIZE_OPTIMIZATION ${NKUI_ENABLE_WEB_SIZE_OPTIMIZATION} CACHE BOOL "" FORCE)
    set(NKCANVAS_ENABLE_RELEASE_RENDER_VERIFICATION ${NKUI_ENABLE_RELEASE_RENDER_VERIFICATION} CACHE BOOL "" FORCE)
    set(NKCANVAS_ENABLE_BUDOUX ${NKUI_ENABLE_BUDOUX} CACHE BOOL "" FORCE)
    set(_nkui_saved_project_source_dir "${PROJECT_SOURCE_DIR}")
    set(PROJECT_SOURCE_DIR "${NKUI_NATIVEKIT_DIR}")
    set(_nkui_saved_build_tests "${NK_BUILD_TESTS}")
    set(_nkui_saved_build_examples "${NK_BUILD_EXAMPLES}")
    set(NK_BUILD_TESTS OFF)
    set(NK_BUILD_EXAMPLES OFF)
    add_subdirectory("${NKCANVAS_SOURCE_DIR}" "${CMAKE_BINARY_DIR}/nativekit-canvas")
    set(NK_BUILD_TESTS "${_nkui_saved_build_tests}")
    set(NK_BUILD_EXAMPLES "${_nkui_saved_build_examples}")
    set(PROJECT_SOURCE_DIR "${_nkui_saved_project_source_dir}")
endif()

if(NOT TARGET NativeKit::canvas)
    message(FATAL_ERROR "UIKit requires NativeKit::canvas")
endif()

set(NKUI_LAYOUT_SOURCES
    src/api_layout_frame.cpp
    src/api_layout_session.cpp
    src/layout/paint_scene.cpp
    src/layout/layout_render_compiler.cpp)

add_library(nativekit_ui ${NK_LIBRARY_TYPE} ${NKUI_LAYOUT_SOURCES})
if(COMMAND nativekit_output_to_package)
    nativekit_output_to_package(nativekit_ui)
endif()
add_library(NativeKit::ui ALIAS nativekit_ui)
target_compile_features(nativekit_ui PRIVATE cxx_std_20)
if(EMSCRIPTEN AND NKUI_ENABLE_WEB_SIZE_OPTIMIZATION)
    target_compile_options(nativekit_ui PRIVATE $<$<CONFIG:Release>:-Os>)
endif()
if(NOT NK_BUILD_TESTS AND NOT NKUI_ENABLE_RELEASE_RENDER_VERIFICATION)
    target_compile_definitions(nativekit_ui PRIVATE $<$<CONFIG:Release>:NKCANVAS_DISABLE_RENDER_VERIFICATION=1>)
endif()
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
        $<BUILD_INTERFACE:${NKCANVAS_SOURCE_DIR}/include>
        $<BUILD_INTERFACE:${NKUI_NATIVEKIT_DIR}/include>
        $<INSTALL_INTERFACE:${CMAKE_INSTALL_INCLUDEDIR}>
    PRIVATE
        src
        "${NKCANVAS_SOURCE_DIR}/src"
        "${NKUI_VENDOR_DIR}/nanovg/src"
        "${NKUI_NATIVEKIT_DIR}/src"
        "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
target_link_libraries(nativekit_ui PUBLIC NativeKit::canvas NativeKit::gpu NativeKit::nativekit)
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
   CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang|AppleClang")
    target_compile_options(nativekit_ui PRIVATE -ffunction-sections -fdata-sections)
    if(NK_LIBRARY_TYPE STREQUAL "SHARED" AND NOT APPLE)
        target_link_options(nativekit_ui PRIVATE -Wl,--gc-sections)
    endif()
endif()

if(NK_BUILD_TESTS)
    add_test(NAME nativekit_ui_dependencies
        COMMAND "${CMAKE_COMMAND}"
            "-DNK_REPO_DIR=${NKUI_NATIVEKIT_DIR}"
            "-DNK_CANVAS_DIR=${NKCANVAS_SOURCE_DIR}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/check-dependencies.cmake")
    find_program(NKUI_BACKEND_XVFB_RUN xvfb-run)
    if(WIN32 OR APPLE OR (UNIX AND NOT ANDROID AND NOT EMSCRIPTEN))
        add_executable(nativekit_ui_backend_smoke_test
            tests/backend_renderer_smoke.cpp)
        target_compile_definitions(nativekit_ui_backend_smoke_test PRIVATE NKGPU_TESTING=1
            NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
        target_include_directories(nativekit_ui_backend_smoke_test PRIVATE
            "${NKUI_NATIVEKIT_DIR}/src" "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
        target_link_libraries(nativekit_ui_backend_smoke_test PRIVATE
            NativeKit::ui NativeKit::gpu NativeKit::nativekit)
        if(WIN32 OR APPLE)
            add_test(NAME nativekit_ui_backend_smoke COMMAND nativekit_ui_backend_smoke_test)
            set_tests_properties(nativekit_ui_backend_smoke PROPERTIES LABELS "graphics;gpu;ui" TIMEOUT 45)
        elseif(NKUI_BACKEND_XVFB_RUN)
            add_test(NAME nativekit_ui_backend_smoke
                COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_backend_smoke_test>)
            set_tests_properties(nativekit_ui_backend_smoke PROPERTIES
                ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1" LABELS "graphics;gpu;ui" TIMEOUT 45)
            add_test(NAME nativekit_ui_backend_smoke_ui_thread
                COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_backend_smoke_test> --render-thread=ui)
            set_tests_properties(nativekit_ui_backend_smoke_ui_thread PROPERTIES
                ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1" LABELS "graphics;gpu;ui;ui-thread" TIMEOUT 45)
        endif()
    endif()

    add_executable(nativekit_ui_layout_render_compiler_test
        tests/layout_render_compiler.cpp
        src/layout/paint_scene.cpp
        src/layout/layout_render_compiler.cpp)
    target_include_directories(nativekit_ui_layout_render_compiler_test PRIVATE
        src "${NKCANVAS_SOURCE_DIR}/src" include "${NKCANVAS_SOURCE_DIR}/include"
        "${NKUI_NATIVEKIT_DIR}/include" "${NKUI_NATIVEKIT_DIR}/modules/gpu/include")
    target_compile_definitions(nativekit_ui_layout_render_compiler_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_link_libraries(nativekit_ui_layout_render_compiler_test PRIVATE
        NativeKit::canvas NativeKit::nativekit)
    add_test(NAME nativekit_ui_layout_render_compiler COMMAND nativekit_ui_layout_render_compiler_test)

    add_executable(nativekit_ui_layout_session_test tests/layout_session.cpp)
    target_compile_definitions(nativekit_ui_layout_session_test PRIVATE
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_link_libraries(nativekit_ui_layout_session_test PRIVATE NativeKit::ui)
    add_test(NAME nativekit_ui_layout_session COMMAND nativekit_ui_layout_session_test)

    add_executable(nativekit_ui_session_render_smoke_test tests/session_render_smoke.cpp)
    target_compile_definitions(nativekit_ui_session_render_smoke_test PRIVATE
        NKGPU_TESTING=1
        NKUI_TEST_FONT_PATH="${NKUI_VENDOR_DIR}/skribidi/example/data/IBMPlexSans-Regular.ttf")
    target_include_directories(nativekit_ui_session_render_smoke_test PRIVATE
        "${NKUI_NATIVEKIT_DIR}/modules/gpu/src")
    target_link_libraries(nativekit_ui_session_render_smoke_test PRIVATE NativeKit::ui)
    if(NOT EMSCRIPTEN AND NOT ANDROID)
        find_package(OpenGL QUIET)
        if(TARGET OpenGL::GL)
            target_link_libraries(nativekit_ui_session_render_smoke_test PRIVATE OpenGL::GL)
        endif()
    endif()
    if(NKUI_BACKEND_XVFB_RUN)
        add_test(NAME nativekit_ui_session_render_smoke
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_session_render_smoke_test>)
        add_test(NAME nativekit_ui_moving_rows
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_session_render_smoke_test>)
        set_tests_properties(nativekit_ui_moving_rows PROPERTIES
            LABELS "graphics;ui" TIMEOUT 45
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1;NKUI_MOVING_ROWS_TEST_ONLY=1")
        add_test(NAME nativekit_ui_kept_draws
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_session_render_smoke_test>)
        set_tests_properties(nativekit_ui_kept_draws PROPERTIES
            LABELS "graphics;ui" TIMEOUT 60
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1;NKUI_KEPT_DRAW_TEST_ONLY=1;NKCANVAS_VERIFY_RENDER=1")
        set_tests_properties(nativekit_ui_session_render_smoke PROPERTIES
            LABELS "graphics;ui" TIMEOUT 45
            ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
    endif()
    if(WIN32 AND NOT CMAKE_CROSSCOMPILING)
        add_test(NAME nativekit_ui_composite_frame
            COMMAND nativekit_ui_session_render_smoke_test --composite-only)
    elseif(UNIX AND NOT APPLE AND NKUI_BACKEND_XVFB_RUN)
        add_test(NAME nativekit_ui_composite_frame
            COMMAND ${NKUI_BACKEND_XVFB_RUN} -a $<TARGET_FILE:nativekit_ui_session_render_smoke_test> --composite-only)
        set_tests_properties(nativekit_ui_composite_frame PROPERTIES ENVIRONMENT "LIBGL_ALWAYS_SOFTWARE=1")
    endif()
    if(TEST nativekit_ui_composite_frame)
        set_tests_properties(nativekit_ui_composite_frame PROPERTIES LABELS "graphics;ui" TIMEOUT 45)
    endif()

    foreach(target IN ITEMS
        nativekit_ui_backend_smoke_test
        nativekit_ui_layout_render_compiler_test
        nativekit_ui_layout_session_test
        nativekit_ui_session_render_smoke_test)
        if(TARGET ${target})
            target_compile_features(${target} PRIVATE cxx_std_20)
        endif()
    endforeach()
    if(WIN32 AND NK_BUILD_SHARED AND CMAKE_VERSION VERSION_GREATER_EQUAL 3.22)
        get_property(nkui_tests DIRECTORY PROPERTY TESTS)
        set_tests_properties(${nkui_tests} PROPERTIES ENVIRONMENT_MODIFICATION
            "PATH=path_list_prepend:$<TARGET_FILE_DIR:NativeKit::nativekit>;PATH=path_list_prepend:$<TARGET_FILE_DIR:NativeKit::gpu>;PATH=path_list_prepend:$<TARGET_FILE_DIR:NativeKit::canvas>")
    endif()
endif()

if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/cmake/HaxeonPrograms.cmake")
    include(cmake/HaxeonPrograms.cmake)
endif()

if(NOT EMSCRIPTEN)
    install(TARGETS nativekit_ui EXPORT NativeKitTargets
        RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
        LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
        ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR})
endif()
install(FILES
    "${NKCANVAS_SOURCE_DIR}/include/nativekit_canvas.h"
    include/nativekit_ui_layout.h
    DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
