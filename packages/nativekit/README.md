# Haxeon NativeKit package

`haxeon-nativekit` builds NativeKit's native core, once, for all the packages that bind it. It has no Haxe API: programs depend on
`haxeon-platform-core`, `haxeon-platform`, `haxeon-net`, `haxeon-http` and the others, which bring it with them.

## What it builds

| Build | Features | For |
| --- | --- | --- |
| the default (`CMakeLists.txt`) | `io`, `ui`, `gpu`, `audio`, `credentials` | apps, and programs with a package that needs windows or the GPU |
| `audio` (`audio/CMakeLists.txt`) | `io`, `audio` | programs with audio and no windows or GPU on Linux, macOS and Windows |
| `headless` (`headless/CMakeLists.txt`) | `io` | programs without windows or audio on Linux, macOS and Windows |

Each package says which features it uses in its manifest's `nativeFeatures`, and a program gets the smallest build that has
all of them. A desktop program whose packages need no more than `io` and `audio` gets the `audio` build: NativeKit's core
without the GPU module and the window backend (`NK_BUILD_WINDOW=OFF`), so building it needs neither OpenGL nor GTK and its
window functions report that there is no backend. A package that
depends on `haxeon-platform` asks for `ui`, which brings the default build back; a package that only needs the event pump,
resources and errors depends on `haxeon-platform-core`.

A desktop program whose packages need no more than
`io` gets the headless build, which has the event queue, HTTP and sockets and links no desktop library; compiled ahead of
time, the program holds it in its executable ([NET.md](../../docs/reference/NET.md#programs-without-windows)). The library is
named `nativekit` in both.

## Building on it

A native package that adds a NativeKit module (`audio`, `canvas`, `credentials`) finds this one with
`find_package(NativeKitPackage)` and calls `nativekit_add_module(<module>)`, both from `cmake/NativeKitPackage.cmake`, so that
NativeKit is neither configured nor built a second time.

## Sources

In a checkout the sources are the `vendor/nativekit` submodule; a published package holds its own copy (`publish.vendor` in
`haxeon.toml`):

```sh
git submodule update --init --recursive vendor/nativekit
```
