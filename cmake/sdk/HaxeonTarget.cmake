# What the build that makes Haxeon's SDK (the checkout's CMakeLists.txt) and the builds that use it (HaxeonConfig.cmake) must
# agree on: how the target a build is for is named, and how a program links the VM. It is part of the SDK, beside
# HaxeonConfig.cmake.
#
#   haxeon_target_architecture(<out>)                x86_64, arm64 or x86, or the processor's own name for another
#   haxeon_target_triple(<out>)                      the name of lib/<target>, as platform.Target spells it: OS-ARCH-ABI, or
#                                                    macos-ARCH and android-ARCH
#   haxeon_link_whole_archive(<target> <library>)    links every object of the static library target <library>
#
#   HAXEON_VM_SYSTEM_LIBRARIES    the system libraries the VM and the runtime compiled into it use
#   HAXEON_MAIN_STACK_OPTIONS     link options that give a program's main thread an 8 MB stack

# The processor is the one the compiler builds for, which CMAKE_SYSTEM_PROCESSOR does not say everywhere: on macOS it is the
# machine's while CMAKE_OSX_ARCHITECTURES chooses another, and with MSVC the developer environment chooses it. A macOS build
# for several architectures at once is `universal`, which no SDK has libraries for.
function(haxeon_target_architecture out)
  set(_arch "")
  if(ANDROID AND ANDROID_ABI)
    set(_arch "${ANDROID_ABI}")
  elseif(APPLE AND CMAKE_OSX_ARCHITECTURES)
    set(_arch "${CMAKE_OSX_ARCHITECTURES}")
    list(REMOVE_DUPLICATES _arch)
    list(LENGTH _arch _count)
    if(_count GREATER 1)
      set(_arch universal)
    endif()
  elseif(CMAKE_C_COMPILER_ARCHITECTURE_ID)
    list(GET CMAKE_C_COMPILER_ARCHITECTURE_ID 0 _arch)
  endif()
  if(NOT _arch)
    set(_arch "${CMAKE_SYSTEM_PROCESSOR}")
  endif()
  string(TOLOWER "${_arch}" _arch)
  if(_arch MATCHES "^(amd64|x86_64|x64)$")
    set(_arch x86_64)
  elseif(_arch MATCHES "^(aarch64|arm64|arm64-v8a)$")
    set(_arch arm64)
  elseif(_arch MATCHES "^(x86|i[3-6]86)$")
    set(_arch x86)
  endif()
  set(${out} "${_arch}" PARENT_SCOPE)
endfunction()

function(haxeon_target_triple out)
  haxeon_target_architecture(_arch)
  if(ANDROID)
    set(_triple "android-${_arch}")
  elseif(WIN32 AND MSVC)
    set(_triple "windows-${_arch}-msvc")
  elseif(WIN32)
    set(_triple "windows-${_arch}-gnu")
  elseif(APPLE)
    set(_triple "macos-${_arch}")
  else()
    set(_triple "linux-${_arch}-gnu")
  endif()
  set(${out} "${_triple}" PARENT_SCOPE)
endfunction()

# Natives and the VM's API are found by name in the running program, so the linker must drop nothing of the library. Zig's
# linker driver rejects the -Xlinker --push-state that CMake's WHOLE_ARCHIVE feature writes for Clang; -Wl, it takes.
function(haxeon_link_whole_archive target library)
  if(CMAKE_C_COMPILER MATCHES "zig-cc(\\.cmd)?$" AND NOT APPLE AND NOT MSVC)
    target_link_libraries(${target} PRIVATE -Wl,--whole-archive ${library} -Wl,--no-whole-archive)
  else()
    target_link_libraries(${target} PRIVATE "$<LINK_LIBRARY:WHOLE_ARCHIVE,${library}>")
  endif()
endfunction()

if(WIN32)
  set(HAXEON_VM_SYSTEM_LIBRARIES advapi32 bcrypt ws2_32 user32 winmm dbghelp dxguid)
elseif(APPLE)
  # The runtime's directory watcher uses FSEvents (native/watch/watch.c).
  set(HAXEON_VM_SYSTEM_LIBRARIES ${CMAKE_DL_LIBS} m pthread "-framework CoreServices")
else()
  set(HAXEON_VM_SYSTEM_LIBRARIES ${CMAKE_DL_LIBS} m pthread)
endif()

# The main thread of a program that runs Haxe code gets the 8 MB stack Linux and macOS give it. Windows reserves only what the
# executable's header asks for, 1 MB by default, and the compiler's recursion (typing an initializer forces the fields it
# reads, each in a nested typing) overflows that on inputs the other platforms compile.
set(HAXEON_MAIN_STACK_OPTIONS)
if(MSVC)
  set(HAXEON_MAIN_STACK_OPTIONS /STACK:8388608)
elseif(WIN32)
  set(HAXEON_MAIN_STACK_OPTIONS -Wl,--stack,8388608)
endif()
