# First-party packages

Haxeon ships first-party packages in the `haxeon` registry under their short names (versioned with Haxeon, such as
`ui = "^0.3"`). Each package uses `closureParameters = "borrowed"` and enforces `documentation = "required"` unless
noted below.

## Adding a package

```sh
haxeon add ui
```

Or declare it directly in `haxeon.toml`:

```toml
[dependencies]
ui = "^0.3"
```

When referencing a local checkout by path, the dependency key matches `package.name`:

```toml
[dependencies]
haxeon-ui = { path = "../packages/ui" }
```

See [Packages CLI](cli/packages.md) and [MANIFEST.md](MANIFEST.md) for registry, Git, and lockfile details.

## Package catalog

| Package | Registry key | Managed API | Purpose | Platforms | Key dependencies |
| --- | --- | --- | --- | --- | --- |
| `haxeon-platform` | `platform` | `haxeon.platform.*` | Windowing, surfaces, input, IME, event pump, and async HTTP (`nativekit-net`). | Desktop, Android, iOS, Web (Vulkan HXI excludes Web) | `haxeon-nativekit` |
| `haxeon-gpu` | `gpu` | `haxeon.gpu.*` | Cross-platform GPU rendering and compute API (`nkgpu_*`). | Desktop, Android, iOS, Web | `haxeon-platform` |
| `haxeon-canvas` | `canvas` | `haxeon.canvas.*` | Retained 2D display lists, vector paths, paints, images, and shaped rich text. | Desktop, Android, iOS, Web | `haxeon-gpu`, `haxeon-nativekit`, `haxeon-platform` |
| `haxeon-ui` | `ui` | `haxeon.ui.*` | Retained layout engine, reactive views, widgets, focus, gestures, and app hosts. | Desktop, Android, iOS, Web | `haxeon-canvas`, `haxeon-editor`, `haxeon-gpu`, `haxeon-nativekit`, `haxeon-platform` |
| `haxeon-audio` | `audio` | `haxeon.audio.*` | Clips, voices, mixer buses, effects, spatial controls, streaming, and DSP synthesis. | Host, Android | `haxeon-nativekit`, `haxeon-platform-core` |
| `haxeon-animation` | `animation` | `haxeon.animation.*` | Renderer-independent glTF import, skeletal animation, and humanoid rig helpers. | Host, Android | None (optional native glTF/ozz provider) |
| `haxeon-editor` | `editor` | `haxeon.editor.*` | Editable UTF-8 documents, Unicode coordinates, and shared 3D viewport lighting presets. | All (pure Haxeon) | None |
| `haxeon-http` | `http` | `haxeon.http.*` | High-level HTTP client, request/response types, headers, and streaming progress. | Desktop, Android, iOS, Web | `haxeon-platform` |
| `haxeon-credentials` | `credentials` | `haxeon.credentials.*` | Platform credential store wrapper (`libsecret-1` loaded dynamically on Linux). | Host | `haxeon-nativekit`, `haxeon-platform` |
| `haxeon-agentkit` | `agentkit` | `haxeon.agent.*` | Headless agent runtime loop (model calls, tools, approvals, events). | All (pure Haxeon) | None |
| `haxeon-agentkit-nativekit` | `agentkit-nativekit` | `haxeon.agent.nativekit.*` | Streaming HTTP transport for `agentkit` backed by NativeKit. | Desktop, Android, iOS, Web | `haxeon-agentkit`, `haxeon-http`, `haxeon-platform` |
| `haxeon-nativekit` | `nativekit` | None (native core) | Builds shared `nativekit` and `nativekit_gpu` libraries shared by native packages. | Desktop, Android, iOS, Web | None |

> Packages backed by NativeKit share one `haxeon-nativekit` core build in the project graph, so depending on several of
> them compiles the native core once.

## Experimental (unpublished)

These packages set `publish = false` and are available only as local path dependencies inside a checkout while their
APIs stabilize ahead of standard library promotion:

| Package | Managed API | Purpose | Key dependencies |
| --- | --- | --- | --- |
| `haxeon-document` | `std.document.*` | HXD document parsing, persistent IDs, and atomic text replacements. | `haxeon-expression` |
| `haxeon-expression` | `std.expression.*` | Expression tree syntax values, references, snapshot evaluation, and units. | None |
| `haxeon-schema` | `std.schema.*` | Typed HXD block bindings, record codecs, defaults, and validation. | `haxeon-expression`, `haxeon-document` |

## API reference

Generated API documentation for each package with Haxeon sources is published alongside the standard library reference
in the site sidebar under **Packages**.
