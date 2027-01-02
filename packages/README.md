# Haxeon packages

| Folder | Package name | Managed API |
| --- | --- | --- |
| `platform` | `haxeon-platform` | `haxeon.platform.*` |
| `platform-core` | `haxeon-platform-core` | `haxeon.platform.*` without windows |
| `http` | `haxeon-http` | `haxeon.http.*` |
| `net` | `haxeon-net` | `haxeon.net.*` |
| `audio` | `haxeon-audio` | `haxeon.audio.*` |
| `animation` | `haxeon-animation` | `haxeon.animation.*` |
| `gpu` | `haxeon-gpu` | `haxeon.gpu.*` |
| `canvas` | `haxeon-canvas` | `haxeon.canvas.*` |
| `image` | `haxeon-image` | `haxeon.image.*` |
| `editor` | `haxeon-editor` | `haxeon.editor.*` |
| [`document`](document/README.md) (experimental, unpublished) | `haxeon-document` | `std.document.*` |
| [`expression`](expression/README.md) (experimental, unpublished) | `haxeon-expression` | `std.expression.*` |
| [`schema`](schema/README.md) (experimental, unpublished) | `haxeon-schema` | `std.schema.*` |
| `ui` | `haxeon-ui` | `haxeon.ui.*` |
| [`ui-hxon`](ui-hxon/README.md) (experimental, unpublished) | `haxeon-ui-hxon` | `haxeon.ui.hxon.*` |
| `ui-recording` (unpublished) | `haxeon-ui-recording` | `haxeon.ui.recording.*` |
| `agentkit` | `haxeon-agentkit` | `haxeon.agent.*` |
| `agentkit-nativekit` | `haxeon-agentkit-nativekit` | `haxeon.agent.nativekit.*` |
| `mcp` | `haxeon-mcp` | `haxeon.mcp.*` |
| `plugin-core` | `haxeon-plugin-core` | pure Haxeon `haxeon.plugins.*` (manifests, order, SDK gen) |
| `plugin-host` | `haxeon-plugin-host` | `haxeon.plugins.*` host bridge + router without compiler |
| `plugins` | `haxeon-plugins` | `haxeon.plugins.*` source compiler + live reloader (checkout only) |
| `nativekit` | `haxeon-nativekit` | none: NativeKit's native core, which the other native packages build on |

Each package here is in the `haxeon` registry under its folder's name, versioned with Haxeon (`ui = "^0.3"`), unless its
manifest says `publish = false`; its `publish` section says what a release leaves out of it
([MANIFEST.md](../docs/reference/MANIFEST.md)). A checkout resolves them from these folders as they are.

[`haxeon.workspace.toml`](haxeon.workspace.toml) holds what the packages share: borrowed closure parameters and the `strict` lint
preset. A manifest states only where it differs. Dependencies between packages stay paths, which publishing turns into versions.

Animation is renderer-independent; its optional `animation/native` provider builds glTF/ozz support.
GPU and Canvas depend on platform, and Audio on platform-core. NativeKit is built once, by the `nativekit` package; audio, credentials,
and canvas each build their NativeKit module on it (`nativekit_add_module`, in
`nativekit/cmake/NativeKitPackage.cmake`), so a program or app using several of them has one NativeKit core.
Platform adds windows, web views, notifications and the application loop to platform-core, which has the event pump, the
runtime without windows, the errors and the base bindings, under the same `haxeon.platform` modules. The raw C bindings are
split with them: `nativekit.ffi.NativeKit` is platform-core's, and `nativekit.ffi.NativeKitWindow` is platform's. HTTP and net depend on
platform-core only, so a server or command-line tool gets a NativeKit without GTK or any other desktop library, and its
release is one executable ([NET.md](../docs/reference/NET.md#programs-without-windows)).
UI depends on platform, GPU, canvas, editor, and nativekit. The editor
package is independent of UI and native services. `ui-hxon` shows and edits HXON documents with UI and the schema package,
neither of which depends on the other. SceneKit remains in Materia,
including the orbit camera (`nativekit.scene.PerspectiveCamera`).

The layering above is written as `[[boundaries]]` in the manifests of the packages it binds, which `haxeon lint` checks
([MANIFEST.md](../docs/reference/MANIFEST.md#module-boundaries)): portable packages reach no platform, UI or graphics module,
headless ones no window, GPU or audio module, and a change to a dependency has to keep them.

Agentkit is a headless agent runtime independent of the platform; `agentkit-nativekit` supplies its
streaming HTTP transport on NativeKit.

The `vendor/nativekit` submodule pins the native implementation. Initialize it
and UI's private dependencies with:

```sh
git submodule update --init --recursive vendor/nativekit
```

Package tooling accepts `NATIVEKIT_DIR` for a separate native checkout. The C
ABI, library names, CMake targets, and generated FFI names retain their NativeKit
names. Managed platform modules formerly imported from the root now require
`haxeon.platform` imports; `nativekit.gpu` and `nativekit.ui` become
`haxeon.gpu` and `haxeon.ui`. Managed UI bindings formerly imported from the root
(such as `Color`, `Canvas`, and `LayoutFrame`) now live in `haxeon.ui`.
