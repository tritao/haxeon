# NativeKit's canvas module, built on the nativekit package's NativeKit: its targets in an app's graph, its build in
# the shared native cache otherwise.
cmake_minimum_required(VERSION 3.21)
project(haxeon_canvas LANGUAGES C CXX)

if(NOT COMMAND nativekit_add_module)
    find_package(NativeKitPackage REQUIRED CONFIG)
endif()

# Export NativeKit::canvas internal C++ symbols so downstream Haxeon packages (such as haxeon-ui's retained
# layout-session bridge) can link NativeKit::canvas directly without duplicating its object library or handle tables.
if(EMSCRIPTEN)
    set(NKCANVAS_EXPORT_INTERNALS OFF CACHE BOOL "Export NativeKit::canvas internals for downstream modules" FORCE)
else()
    set(NKCANVAS_EXPORT_INTERNALS ON CACHE BOOL "Export NativeKit::canvas internals for downstream modules" FORCE)
endif()
nativekit_add_module(canvas)

# In the shared native cache, export NativeKitCanvasPackageConfig.cmake so dependent packages (packages/ui/native)
# find NativeKit::canvas via CMAKE_PREFIX_PATH without rebuilding it.
if(PROJECT_IS_TOP_LEVEL AND NOT EMSCRIPTEN)
    export(EXPORT NativeKitCanvasTargets NAMESPACE NativeKit:: FILE "${CMAKE_BINARY_DIR}/NativeKitCanvasTargets.cmake")
    file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/NativeKitCanvasPackageConfig.cmake" @ONLY CONTENT [[
# Written by the canvas package's build: NativeKit::canvas as it was built in this directory.
if(NOT TARGET NativeKit::nativekit)
    find_package(NativeKitPackage REQUIRED CONFIG)
endif()
include("${CMAKE_CURRENT_LIST_DIR}/NativeKitCanvasTargets.cmake")
]])
endif()
