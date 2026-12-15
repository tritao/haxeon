foreach(dependency IN ITEMS harfbuzz sheenbidi libunibreak skribidi)
    # A submodule in a checkout, its files in a published package: either way, not an empty directory.
    file(GLOB _nkui_vendored "${NKUI_VENDOR_DIR}/${dependency}/*")
    if(NOT _nkui_vendored)
        message(FATAL_ERROR
            "${dependency} submodule is missing; run git submodule update --init")
    endif()
endforeach()
file(GLOB _nkui_vendored "${NKUI_VENDOR_DIR}/budouxc/*")
if(NKUI_ENABLE_BUDOUX AND NOT _nkui_vendored)
    message(FATAL_ERROR
        "budouxc submodule is missing; run git submodule update --init")
endif()

set(HB_BUILD_SUBSET OFF CACHE BOOL "" FORCE)
set(HB_BUILD_UTILS OFF CACHE BOOL "" FORCE)
set(HB_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(HB_BUILD_DOCS OFF CACHE BOOL "" FORCE)
set(SKIP_INSTALL_LIBRARIES ON)
option(NKUI_ENABLE_HARFBUZZ_MINI
    "Build the private native HarfBuzz copy without legacy and AAT shaping"
    ON)
option(NKUI_ENABLE_HARFBUZZ_SIZE_OPTIMIZATION
    "Compile the private HarfBuzz copy for smaller Release code"
    ON)
set(NKUI_HARFBUZZ_BUILD_DIR "${CMAKE_CURRENT_BINARY_DIR}/third_party/harfbuzz")
set(NKUI_SAVED_BUILD_SHARED_LIBS "${BUILD_SHARED_LIBS}")
set(BUILD_SHARED_LIBS OFF)
# HarfBuzz looks for Python only to run its tests and to generate GObject bindings, neither of which is built here.
# An outer project may have set the switch itself, so its value is kept and put back afterwards.
set(_nkui_python_switch_set FALSE)
if(DEFINED CMAKE_DISABLE_FIND_PACKAGE_Python3)
    set(_nkui_python_switch_set TRUE)
    set(_nkui_python_switch_value "${CMAKE_DISABLE_FIND_PACKAGE_Python3}")
endif()
if(NOT HB_HAVE_GOBJECT AND NOT HB_HAVE_INTROSPECTION)
    set(CMAKE_DISABLE_FIND_PACKAGE_Python3 TRUE)
endif()
# HarfBuzz's function and header checks cost one try_compile each. With MSVC for x64 their results are known, so they are
# given here as the checks would cache them; other compilers and targets still run the checks.
# The results were taken from HarfBuzz 11.0.0 (submodule revision ea6a172f84f2). They are used only while the vendored
# copy still reports that version in src/hb-version.h; after a submodule bump the real checks run instead.
set(_nkui_harfbuzz_seed_version "11.0.0")
set(_nkui_harfbuzz_version "")
if(EXISTS "${NKUI_VENDOR_DIR}/harfbuzz/src/hb-version.h")
    file(STRINGS "${NKUI_VENDOR_DIR}/harfbuzz/src/hb-version.h" _nkui_harfbuzz_version_lines
        REGEX "^#define HB_VERSION_(MAJOR|MINOR|MICRO) [0-9]+")
    set(_nkui_harfbuzz_parts "")
    foreach(_nkui_part IN ITEMS MAJOR MINOR MICRO)
        foreach(_nkui_line IN LISTS _nkui_harfbuzz_version_lines)
            if(_nkui_line MATCHES "^#define HB_VERSION_${_nkui_part} ([0-9]+)")
                list(APPEND _nkui_harfbuzz_parts "${CMAKE_MATCH_1}")
            endif()
        endforeach()
    endforeach()
    string(REPLACE ";" "." _nkui_harfbuzz_version "${_nkui_harfbuzz_parts}")
endif()
if(CMAKE_C_COMPILER_ID STREQUAL "MSVC" AND CMAKE_C_COMPILER_ARCHITECTURE_ID STREQUAL "x64"
        AND _nkui_harfbuzz_version STREQUAL _nkui_harfbuzz_seed_version)
    foreach(_nkui_check IN ITEMS
            HAVE_ATEXIT=1 HAVE_MPROTECT= HAVE_SYSCONF= HAVE_GETPAGESIZE= HAVE_MMAP= HAVE_ISATTY=1
            HAVE_UNISTD_H= HAVE_SYS_MMAN_H= HAVE_STDBOOL_H=1)
        string(REGEX MATCH "^([A-Z_]+)=(.*)$" _nkui_matched "${_nkui_check}")
        if(NOT DEFINED CACHE{${CMAKE_MATCH_1}})
            set(${CMAKE_MATCH_1} "${CMAKE_MATCH_2}" CACHE INTERNAL "Known for MSVC x64")
        endif()
    endforeach()
endif()
add_subdirectory("${NKUI_VENDOR_DIR}/harfbuzz" "${NKUI_HARFBUZZ_BUILD_DIR}" EXCLUDE_FROM_ALL)
if(_nkui_python_switch_set)
    set(CMAKE_DISABLE_FIND_PACKAGE_Python3 "${_nkui_python_switch_value}")
else()
    unset(CMAKE_DISABLE_FIND_PACKAGE_Python3)
endif()
set(BUILD_SHARED_LIBS "${NKUI_SAVED_BUILD_SHARED_LIBS}")
unset(NKUI_SAVED_BUILD_SHARED_LIBS)
set_target_properties(harfbuzz PROPERTIES POSITION_INDEPENDENT_CODE YES)

# HarfBuzz is linked privately into the shared UI library. Keep its API and
# implementation symbols out of the UI library's dynamic symbol table; the
# public HarfBuzz target used by static builds retains its normal visibility.
if(NK_LIBRARY_TYPE STREQUAL "SHARED" AND NOT EMSCRIPTEN)
    set_target_properties(harfbuzz PROPERTIES
        CXX_VISIBILITY_PRESET hidden
        VISIBILITY_INLINES_HIDDEN YES)
    if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang|AppleClang")
        target_compile_options(harfbuzz PRIVATE -fno-semantic-interposition)
    endif()
endif()
if((NK_LIBRARY_TYPE STREQUAL "SHARED" AND NOT EMSCRIPTEN) OR EMSCRIPTEN)
    target_compile_definitions(harfbuzz PRIVATE
        HB_NO_BUFFER_MESSAGE
        HB_NO_BUFFER_SERIALIZE
        HB_NO_BUFFER_VERIFY
        HB_NO_MATH
        HB_NO_META
        HB_NO_OT_SHAPE_FRACTIONS)
    if(EMSCRIPTEN)
        target_compile_definitions(harfbuzz PRIVATE
            HB_NO_MT
            HB_NO_VAR
            HB_NO_VERTICAL
            HB_NO_NAME
            HB_NO_MMAP
            HB_NO_GETENV
            HB_NO_ATEXIT
            HB_NO_ERRNO
            HB_NO_SETLOCALE
            HB_DISABLE_DEPRECATED
            HB_NO_HINTING
            HB_NO_LAYOUT_COLLECT_GLYPHS
            HB_NO_LAYOUT_RARELY_USED
            HB_NO_LAYOUT_UNUSED
            HB_NO_UCD_UNASSIGNED
            HB_OPTIMIZE_SIZE_MORE)
    endif()
    # CoreText's glyph-name callbacks in the pinned HarfBuzz need OT glyph names on Apple.
    if(NOT APPLE)
        target_compile_definitions(harfbuzz PRIVATE HB_NO_OT_FONT_GLYPH_NAMES)
        if(NKUI_ENABLE_HARFBUZZ_MINI)
            target_compile_definitions(harfbuzz PRIVATE HB_MINI)
        else()
            target_compile_definitions(harfbuzz PRIVATE HB_NO_AAT)
        endif()
    endif()
endif()
if(NKUI_ENABLE_HARFBUZZ_SIZE_OPTIMIZATION AND
   CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang|AppleClang")
    if(EMSCRIPTEN)
        target_compile_options(harfbuzz PRIVATE $<$<CONFIG:Release>:-Oz>)
    else()
        target_compile_options(harfbuzz PRIVATE $<$<CONFIG:Release>:-Os>)
    endif()
endif()
# The pinned CoreText backend uses an int format for unsigned diagnostic values;
# keep this third-party warning out of AppleClang builds.
target_compile_options(harfbuzz PRIVATE
    $<$<CXX_COMPILER_ID:AppleClang>:-Wno-format>
    $<$<CXX_COMPILER_ID:AppleClang>:-Wno-error=format>)
set_property(TARGET harfbuzz PROPERTY INTERFACE_INCLUDE_DIRECTORIES
    "$<BUILD_INTERFACE:${NKUI_VENDOR_DIR}/harfbuzz/src>"
    "$<BUILD_INTERFACE:${NKUI_HARFBUZZ_BUILD_DIR}/src>")

add_library(nkui_sheenbidi STATIC
    "${NKUI_VENDOR_DIR}/sheenbidi/Source/SheenBidi.c")
target_compile_definitions(nkui_sheenbidi PRIVATE SB_CONFIG_UNITY)
target_include_directories(nkui_sheenbidi
    PUBLIC "$<BUILD_INTERFACE:${NKUI_VENDOR_DIR}/sheenbidi/Headers>"
    PRIVATE "${NKUI_VENDOR_DIR}/sheenbidi/Source")

add_library(nkui_libunibreak STATIC
    "${NKUI_VENDOR_DIR}/libunibreak/src/eastasianwidthdata.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/eastasianwidthdef.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/emojidata.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/emojidef.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/graphemebreak.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/graphemebreakdata.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/indicconjunctbreakdata.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/linebreak.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/linebreakdata.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/linebreakdef.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/unibreakbase.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/unibreakdef.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/wordbreak.c"
    "${NKUI_VENDOR_DIR}/libunibreak/src/wordbreakdata.c")
target_include_directories(nkui_libunibreak PUBLIC
    "$<BUILD_INTERFACE:${NKUI_VENDOR_DIR}/libunibreak/src>")

if(NKUI_ENABLE_BUDOUX)
    add_library(nkui_budouxc STATIC
        "${NKUI_VENDOR_DIR}/budouxc/src/budoux.c")
    target_compile_features(nkui_budouxc PUBLIC c_std_17)
    target_include_directories(nkui_budouxc
        PUBLIC "$<BUILD_INTERFACE:${NKUI_VENDOR_DIR}/budouxc/include>"
        PRIVATE "${NKUI_VENDOR_DIR}/budouxc/src")
endif()

set(NKUI_SKRIBIDI_DIR "${NKUI_VENDOR_DIR}/skribidi")
add_library(nkui_skribidi STATIC
    "${NKUI_SKRIBIDI_DIR}/src/skb_attributes.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_attribute_collection.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_canvas.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_common.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_editor.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_editor_rules.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_font_collection.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_icon_collection.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_image_atlas.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_layout.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_layout_cache.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_rasterizer.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_rich_layout.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_rich_text.c"
    "${NKUI_SKRIBIDI_DIR}/src/skb_text.c")
target_compile_features(nkui_skribidi PUBLIC c_std_17)
target_include_directories(nkui_skribidi
    PUBLIC "$<BUILD_INTERFACE:${NKUI_SKRIBIDI_DIR}/include>"
    PRIVATE "${NKUI_SKRIBIDI_DIR}/src")
target_link_libraries(nkui_skribidi PRIVATE
    "$<BUILD_INTERFACE:harfbuzz>"
    "$<INSTALL_INTERFACE:NativeKit::ui_harfbuzz>"
    nkui_sheenbidi nkui_libunibreak)
if(EMSCRIPTEN)
    # Skribidi's platform detector checks the lowercase emscripten macro,
    # while Emscripten defines the standard uppercase spelling.
    target_compile_definitions(nkui_skribidi PRIVATE SKB_PLATFORM_POSIX)
endif()
if(NKUI_ENABLE_BUDOUX)
    target_link_libraries(nkui_skribidi PRIVATE nkui_budouxc)
else()
    target_compile_definitions(nkui_skribidi PRIVATE SKB_DISABLE_BUDOUX)
endif()
if(NOT WIN32)
    target_link_libraries(nkui_skribidi PRIVATE m)
endif()

set(NKUI_SKRIBIDI_TARGETS nkui_sheenbidi nkui_libunibreak nkui_skribidi)
if(TARGET nkui_budouxc)
    list(APPEND NKUI_SKRIBIDI_TARGETS nkui_budouxc)
endif()
foreach(target IN LISTS NKUI_SKRIBIDI_TARGETS)
    set_target_properties(${target} PROPERTIES
        POSITION_INDEPENDENT_CODE YES
        C_VISIBILITY_PRESET hidden)
    if(EMSCRIPTEN)
        target_compile_options(${target} PRIVATE $<$<CONFIG:Release>:-Oz>)
    endif()
endforeach()
