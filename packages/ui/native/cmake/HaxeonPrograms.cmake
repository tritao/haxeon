# Haxeon-side programs (showcase, virtual-list benchmark, host-idle test) compiled by the Haxeon CLI against this
# native build tree. Kept separate from nativekit_ui's standalone CMakeLists.txt so the native module can be moved to
# NativeKit without Haxeon build wiring.

# Capture the compiler checkout in the build cache so CTest and custom
# targets keep using the same Haxeon branch across reconfigures.
set(NKUI_HAXEON_DIR "$ENV{HAXEON_DIR}" CACHE PATH
    "Haxeon checkout used to compile the NativeKit UI sources")
if(NOT NKUI_HAXEON_DIR)
    set(NKUI_HAXEON_DIR "${NKUI_PACKAGE_DIR}/../.." CACHE PATH
        "Haxeon checkout used to compile the NativeKit UI sources" FORCE)
endif()
# The Haxeon programs of this tree, the showcase and the virtual-list bench, each compiled once per build of this tree
# by the Haxeon CLI from its own manifest (the CLI caches the compile, so an unchanged program costs a couple of
# seconds), on every desktop host, into this tree: nothing is written beside their sources. The bench's test runs its
# module on the checkout's VM against this tree's libraries and builds nothing itself; a fixture test builds each
# program first. The UI's own tests are the tests project (`haxeon test --project packages/ui`), and the showcase's
# scenarios run through `haxeon run` (.github/workflows/nativekit-packages.yml).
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
        set(NKUI_PROGRAM_LIBRARY_DIRS "$<TARGET_FILE_DIR:nativekit_ui>" "$<TARGET_FILE_DIR:NativeKit::canvas>"
            "$<TARGET_FILE_DIR:nativekit>" "$<TARGET_FILE_DIR:nativekit_gpu>"
            "${NKUI_HAXEON_DIR}/out" "${NKUI_HAXEON_DIR}/out/sdk/bin")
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
        set(NKUI_FONT_DATA "${NKUI_NATIVEKIT_DIR}/modules/canvas/vendor/skribidi/example/data")
        set(NKUI_PROGRAM_ENVIRONMENT
            "${NKUI_PROGRAM_LIBRARY_VARIABLE}=${NKUI_PROGRAM_LIBRARY_PATH}"
            "NKUI_TEST_FONT_PATH=${NKUI_FONT_DATA}/IBMPlexSans-Regular.ttf")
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
    endfunction()

    nkui_haxeon_program(nativekit_ui_virtual_list_bench "${NKUI_PACKAGE_DIR}/bench")
    nkui_haxeon_program(nativekit_ui_host_idle "${NKUI_PACKAGE_DIR}/tests/host-idle")
    # The showcase, for the tools that run it from this tree (tools/showcase.sh, the native visual suite).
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
        # Prints the virtual collections' timings, and fails when a window builds more than its overscan bound or a kept
        # frame is not reused.
        nkui_haxeon_test(nativekit_ui_virtual_list_bench nativekit_ui_virtual_list_bench "ui;haxe;performance" 300)
        # Fails when a frame in which nothing changes allocates more than its budget, counted over the whole host loop.
        nkui_haxeon_test(nativekit_ui_host_idle nativekit_ui_host_idle "ui;haxe;performance" 300 --frames=480)
    endif()
endif()
