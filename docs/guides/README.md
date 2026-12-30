# Guides

Step-by-step guides to building apps with Haxeon. Read them in order: each one builds on what the one before it showed.

## App path

Follow these guides in order to go from install to shipping an app:

0. [Get started](00-get-started.md): install a C and C++ toolchain, CMake and Haxeon, and verify with `haxeon doctor`.
1. [Your first app](01-first-app.md): create an app, run it, change it, and build it for release.
2. [Live editing](02-live-editing.md): edit an app while it runs, and see what patches versus reloads.
3. [UI basics](03-ui-basics.md): layout, text, lists, forms, navigation, and theming in a task list app.
5. [Shipping](05-shipping.md): desktop release builds, Android APKs, and web bundles.

## Topical guides

Read these when you need native interop or custom GPU rendering:

4. [Calling a C or C++ library](04-calling-c-and-cpp.md): import a C or C++ header, build it with CMake, and call it.
6. [GPU basics](06-gpu-basics.md): draw with the `gpu` package, run a compute shader, and embed a GPU viewport in a UI.
7. [Calling a Rust crate](07-calling-rust.md): build a `cdylib` with Cargo and bind it with a handwritten `.hxi` file.

The commands and options are in the [CLI reference](../reference/CLI.md), and the project file in the
[manifest reference](../reference/MANIFEST.md).

To study the syntax, read [Learn the language](../learn/README.md). To bring experience or code from another platform,
start with [Coming from another platform](../coming-from/README.md).
