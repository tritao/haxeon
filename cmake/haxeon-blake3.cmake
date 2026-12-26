# Official BLAKE3 C implementation with runtime-dispatched SIMD (vendor/blake3).
# Included by the root CMakeLists.txt and native/android/cpp/CMakeLists.txt so desktop, AOT, and Android builds
# compile the same BLAKE3 SIMD object library (`haxeon_blake3_objects`).

include_guard(GLOBAL)

set(_haxeon_blake3_dir "${CMAKE_CURRENT_LIST_DIR}/../vendor/blake3")
get_filename_component(_haxeon_blake3_dir "${_haxeon_blake3_dir}" ABSOLUTE)

# Determine the target architecture for SIMD selection. On macOS, honor CMAKE_OSX_ARCHITECTURES (falling back to
# portable C for multi-architecture universal builds); on Android, honor ANDROID_ABI; on MSVC, prefer
# CMAKE_C_COMPILER_ARCHITECTURE_ID.
set(_haxeon_blake3_arch "other")
if(DEFINED ANDROID_ABI AND ANDROID_ABI)
  if(ANDROID_ABI STREQUAL "arm64-v8a")
    set(_haxeon_blake3_arch "arm64")
  elseif(ANDROID_ABI STREQUAL "x86_64")
    set(_haxeon_blake3_arch "x86_64")
  elseif(ANDROID_ABI STREQUAL "armeabi-v7a")
    set(_haxeon_blake3_arch "armv7")
  elseif(ANDROID_ABI STREQUAL "x86")
    set(_haxeon_blake3_arch "x86")
  endif()
elseif(APPLE AND CMAKE_OSX_ARCHITECTURES)
  list(LENGTH CMAKE_OSX_ARCHITECTURES _haxeon_blake3_osx_arch_count)
  if(_haxeon_blake3_osx_arch_count EQUAL 1)
    string(TOLOWER "${CMAKE_OSX_ARCHITECTURES}" _haxeon_blake3_osx_arch)
    if(_haxeon_blake3_osx_arch MATCHES "^(arm64|aarch64)$")
      set(_haxeon_blake3_arch "arm64")
    elseif(_haxeon_blake3_osx_arch MATCHES "^(x86_64|amd64)$")
      set(_haxeon_blake3_arch "x86_64")
    endif()
  endif()
else()
  if(MSVC AND DEFINED CMAKE_C_COMPILER_ARCHITECTURE_ID AND CMAKE_C_COMPILER_ARCHITECTURE_ID)
    string(TOLOWER "${CMAKE_C_COMPILER_ARCHITECTURE_ID}" _haxeon_blake3_proc)
  else()
    string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" _haxeon_blake3_proc)
  endif()
  if(_haxeon_blake3_proc MATCHES "^(x86_64|amd64|x64)$")
    if(CMAKE_SIZEOF_VOID_P EQUAL 4)
      set(_haxeon_blake3_arch "x86")
    else()
      set(_haxeon_blake3_arch "x86_64")
    endif()
  elseif(_haxeon_blake3_proc MATCHES "^(i[3-6]86|x86)$")
    set(_haxeon_blake3_arch "x86")
  elseif(_haxeon_blake3_proc MATCHES "^(aarch64|arm64|arm64ec|armv8|armv8a)$")
    set(_haxeon_blake3_arch "arm64")
  endif()
endif()

# Upstream BLAKE3 NEON is little-endian only.
if(_haxeon_blake3_arch MATCHES "^(arm64|armv7)$" AND CMAKE_C_BYTE_ORDER STREQUAL "BIG_ENDIAN")
  set(_haxeon_blake3_arch "other")
endif()

set(HAXEON_BLAKE3_SIMD_TYPE "portable")
if(_haxeon_blake3_arch STREQUAL "x86_64")
  if(NOT MSVC AND (CMAKE_C_COMPILER_ID STREQUAL "GNU"
      OR CMAKE_C_COMPILER_ID STREQUAL "Clang"
      OR CMAKE_C_COMPILER_ID STREQUAL "AppleClang"))
    if(WIN32 OR CYGWIN)
      set(HAXEON_BLAKE3_SIMD_TYPE "amd64-asm-windows-gnu")
    else()
      set(HAXEON_BLAKE3_SIMD_TYPE "amd64-asm-unix")
    endif()
  else()
    set(HAXEON_BLAKE3_SIMD_TYPE "x86-intrinsics")
  endif()
elseif(_haxeon_blake3_arch STREQUAL "x86")
  set(HAXEON_BLAKE3_SIMD_TYPE "x86-intrinsics")
elseif(_haxeon_blake3_arch STREQUAL "arm64" OR _haxeon_blake3_arch STREQUAL "armv7")
  set(HAXEON_BLAKE3_SIMD_TYPE "neon-intrinsics")
endif()

set(_haxeon_blake3_sources
  "${_haxeon_blake3_dir}/blake3.c"
  "${_haxeon_blake3_dir}/blake3_dispatch.c"
  "${_haxeon_blake3_dir}/blake3_portable.c"
)

set(_haxeon_blake3_defs)
if(WIN32)
  list(APPEND _haxeon_blake3_defs BLAKE3_API= BLAKE3_PRIVATE=)
else()
  list(APPEND _haxeon_blake3_defs
    "BLAKE3_API=__attribute__((visibility(\"hidden\")))"
    "BLAKE3_PRIVATE=__attribute__((visibility(\"hidden\")))"
  )
endif()

if(HAXEON_BLAKE3_SIMD_TYPE STREQUAL "amd64-asm-unix")
  enable_language(ASM)
  list(APPEND _haxeon_blake3_sources
    "${_haxeon_blake3_dir}/blake3_sse2_x86-64_unix.S"
    "${_haxeon_blake3_dir}/blake3_sse41_x86-64_unix.S"
    "${_haxeon_blake3_dir}/blake3_avx2_x86-64_unix.S"
    "${_haxeon_blake3_dir}/blake3_avx512_x86-64_unix.S"
  )
elseif(HAXEON_BLAKE3_SIMD_TYPE STREQUAL "amd64-asm-windows-gnu")
  enable_language(ASM)
  list(APPEND _haxeon_blake3_sources
    "${_haxeon_blake3_dir}/blake3_sse2_x86-64_windows_gnu.S"
    "${_haxeon_blake3_dir}/blake3_sse41_x86-64_windows_gnu.S"
    "${_haxeon_blake3_dir}/blake3_avx2_x86-64_windows_gnu.S"
    "${_haxeon_blake3_dir}/blake3_avx512_x86-64_windows_gnu.S"
  )
elseif(HAXEON_BLAKE3_SIMD_TYPE STREQUAL "x86-intrinsics")
  list(APPEND _haxeon_blake3_sources
    "${_haxeon_blake3_dir}/blake3_sse2.c"
    "${_haxeon_blake3_dir}/blake3_sse41.c"
    "${_haxeon_blake3_dir}/blake3_avx2.c"
    "${_haxeon_blake3_dir}/blake3_avx512.c"
  )
  if(MSVC AND NOT CMAKE_C_COMPILER_ID MATCHES "Clang")
    # MSVC enables SSE2 and SSE4.1 intrinsics without extra /arch flags on x64 (and /arch:AVX would emit VEX
    # instructions inside blake3_sse41.c, faulting on SSE4.1-only CPUs). On 32-bit x86, enable SSE2 explicitly.
    if(_haxeon_blake3_arch STREQUAL "x86")
      set_source_files_properties("${_haxeon_blake3_dir}/blake3_sse2.c" PROPERTIES COMPILE_OPTIONS "/arch:SSE2")
    endif()
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_avx2.c" PROPERTIES COMPILE_OPTIONS "/arch:AVX2")
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_avx512.c" PROPERTIES COMPILE_OPTIONS "/arch:AVX512")
  else()
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_sse2.c" PROPERTIES COMPILE_OPTIONS "-msse2")
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_sse41.c" PROPERTIES COMPILE_OPTIONS "-msse4.1")
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_avx2.c" PROPERTIES COMPILE_OPTIONS "-mavx2")
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_avx512.c" PROPERTIES COMPILE_OPTIONS "-mavx512f;-mavx512vl")
  endif()
elseif(HAXEON_BLAKE3_SIMD_TYPE STREQUAL "neon-intrinsics")
  list(APPEND _haxeon_blake3_sources "${_haxeon_blake3_dir}/blake3_neon.c")
  list(APPEND _haxeon_blake3_defs BLAKE3_USE_NEON=1)
  if(_haxeon_blake3_arch STREQUAL "armv7" AND NOT MSVC)
    set_source_files_properties("${_haxeon_blake3_dir}/blake3_neon.c" PROPERTIES COMPILE_OPTIONS "-mfpu=neon")
  endif()
else()
  list(APPEND _haxeon_blake3_defs
    BLAKE3_USE_NEON=0
    BLAKE3_NO_SSE2
    BLAKE3_NO_SSE41
    BLAKE3_NO_AVX2
    BLAKE3_NO_AVX512
  )
endif()

add_library(haxeon_blake3_objects OBJECT ${_haxeon_blake3_sources})
set_target_properties(haxeon_blake3_objects PROPERTIES
  POSITION_INDEPENDENT_CODE ON
  C_STANDARD 11
  C_STANDARD_REQUIRED ON
  C_VISIBILITY_PRESET hidden
)
target_include_directories(haxeon_blake3_objects PRIVATE "${_haxeon_blake3_dir}")
target_compile_definitions(haxeon_blake3_objects PRIVATE ${_haxeon_blake3_defs})
if(CMAKE_C_COMPILER_ID STREQUAL "MSVC")
  target_compile_options(haxeon_blake3_objects PRIVATE /experimental:c11atomics)
endif()

message(STATUS "Haxeon BLAKE3 SIMD: ${HAXEON_BLAKE3_SIMD_TYPE} (arch=${_haxeon_blake3_arch})")
