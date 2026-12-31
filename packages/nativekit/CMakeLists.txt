# The nativekit package: NativeKit, the native core the other packages bind (packages/README.md), built once for all of
# them. In an app's runner it is added to the graph before the packages that depend on it, which then use its targets
# (NativeKit::nativekit, NativeKit::gpu) and nativekit_add_module instead of adding NativeKit themselves
# (docs/design/PROJECT_BUILDS.md, one native graph per app). Built on its own, in the shared native cache for programs that
# are not apps, it leaves the same for their trees in its build directory (below).
cmake_minimum_required(VERSION 3.21)
project(haxeon_nativekit LANGUAGES C CXX)

include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/NativeKitPackage.cmake")

# The core and the GPU module, which UI uses; the other modules are built by the packages that bind them
# (nativekit_add_module). NativeKit's own tests and examples stay out of an app's build, as do nativekit_io, which an app
# has no use for beside nativekit, and the shader tool, which the SDK has.
set(NK_BUILD_SHARED ON CACHE BOOL "Build NativeKit as a shared library")
set(NK_BUILD_GPU ON CACHE BOOL "Build NativeKit's GPU module, which the UI package uses" FORCE)
set(NK_BUILD_CORE ON CACHE BOOL "Build the full GUI nativekit library" FORCE)
set(NK_BUILD_WINDOW ON CACHE BOOL "Build NativeKit's window backend" FORCE)
set(NK_BUILD_HEADLESS OFF CACHE BOOL "Build nativekit_io" FORCE)
set(NK_BUILD_SHADER_TOOLS OFF CACHE BOOL "Build the native GPU shader driver" FORCE)
set(NK_BUILD_TESTS OFF CACHE BOOL "Build NativeKit tests" FORCE)
set(NK_BUILD_EXAMPLES OFF CACHE BOOL "Build NativeKit examples" FORCE)
if(EMSCRIPTEN)
    set(NK_TRACE OFF CACHE BOOL "Disable NativeKit trace points on Emscripten" FORCE)
endif()
add_subdirectory("${NATIVEKIT_SOURCE_DIR}" nativekit)
nativekit_output_to_package(nativekit nativekit_gpu)
# The target the package's manifest names: both libraries it declares (native.cmake.libraries), which `nativekit` alone
# leaves out of a build that is not an app's.
add_custom_target(haxeon_nativekit DEPENDS nativekit nativekit_gpu)

if(PROJECT_IS_TOP_LEVEL)
    nativekit_export_package(NativeKitTargets NativeKitGpuTargets)
endif()
