# Project templates

`haxeon create` copies one of these directories into a new project (docs/design/PROJECT_BUILDS.md), replacing each
`{{NAME}}` with the project's value:

| Placeholder | Value |
| --- | --- |
| `{{package}}` | the package name: the project directory's name |
| `{{c_name}}` | the package name as a C identifier (`-` replaced by `_`, lowercased) |
| `{{name}}` | the app's display name |
| `{{id}}` | the app's reverse-domain identifier (`--org` and the package name) |
| `{{platforms}}` | the app's platforms as a TOML array |
| `{{haxeon_version}}` | Haxeon's major and minor version (`0.3`): the SDK a runner finds, the Haxeon the project is compatible with, and the range of the packages from the `haxeon` registry, versioned with it |
| `{{runner_version}}` | the runner template version written to `.haxeon-runner-version` and checked by `haxeon build` |

A top-level directory named after a platform (`linux/`, `macos/`, `windows/`, `android/`, `web/`) is that platform's
runner project (docs/design/PROJECT_BUILDS.md). Apps use SDK-managed runners by default (materialized under
`build/generated/<platform>/runner/` on build) and only copy platform runner directories into the project when the user
runs `haxeon create . --eject [PLATFORM[,...]]`; ejected runners are updated in place with
`haxeon create . --update-runner`. A file whose name ends in
`.template` loses that suffix when it is copied, so a template can hold a file the repository
would otherwise treat as its own (a `haxeon.toml`). Each template is created, built and run by
`tests/integration/test-project-templates.hx`.

The guides start from the app template (docs/guides/01-first-app.md): their example projects under `docs/guides/examples/`
are its output with the guides' changes, so a change to the template's `haxeon.toml` or `src/Main.hx` goes there too
(`tests/integration/test-docs-guides.hx` checks the manifest).

The app template uses the UI counter on desktop and a managed entry point on Android and web.
The Android project packages the SDK host and generated assets. The web page loads the SDK's prebuilt Wasm host, or, when a
native package needs one the SDK lacks, the host `web/CMakeLists.txt` builds with Emscripten.

The app template includes an optional `shaders/Quad.glsl`. Move it under
`src/shaders/` to build it with the project. See
[Writing shaders](../docs/reference/WRITING_SHADERS.md).
