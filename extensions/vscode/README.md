# Haxeon VS Code extension

The extension provides Haxeon language support, code snippets, Test Explorer integration, source debugging,
and a realtime profiler. Put `haxeon` on `PATH` or set `haxeon.server.path` to the CLI executable. The
language server uses `haxeon lsp` by default.

## Snippets and Test Explorer

Idiomatic Haxeon snippets are available in `.hx` files for types (`struct`, `enum`, `rawenum`, `class`,
`interface`), functions and properties (`fn`, `afn`, `main`, `test`, `prop`, `privset`), control flow and
cleanup (`ifis`, `switch`, `forin`, `forinc`, `scoped`, `defer`), and typed serialization (`jenc`, `jdec`,
`tdec`).

The Test Explorer discovers `@:test` functions in Haxeon projects and runs them via `haxeon test`.

## HXON documents

`.hxon` files have highlighting, diagnostics, go to definition and rename for `#id`s, hovers, completion and formatting. Put a
`NAME.schema.hxon` beside `NAME.hxon`, or anywhere in the workspace, to have the document checked and completed against it.
See [`haxeon lsp`](../../docs/reference/cli/tools.md#lsp).

## Debug a project

1. Open a folder containing `haxeon.toml` and set a breakpoint in a `.hx` file.
2. Press **F5**. If VS Code asks for a debugger, select **Haxeon**.

The extension builds the host development target and starts either the desktop app runner or the HashLink VM
with the debugger waiting. The debug adapter, `haxeon debug-adapter`, supports source breakpoints, stepping, call stacks, and variables.
The adapter runs on x64 and ARM64 Linux, x64 Windows, and Intel macOS. On macOS, the target and debugger need the OS permissions
for native debugging.

Use the **Haxeon: Launch** configuration snippet for a project in a subdirectory (set `cwd`) or to pass
program `args`. To attach locally, start the project with `haxeon run --debug-port 6112` and select a
**Haxeon: Attach** configuration with the same port. Set `program` if the running build's bytecode is somewhere
other than `build/host/main.hl` relative to `cwd`. Set `sourceRoots` for sources outside the default `src` directory.
Attaching requires permission to debug the already running process. Linux ptrace restrictions can prevent this even when F5 launch works.

## Debug natively, ahead of time

Set `"backend": "aot"` on a launch configuration (the **Haxeon: Launch native (AOT)** snippet) to debug a console program
compiled to C and built by the C compiler, so that Haxe, the runtime and native libraries are frames of one native debugger:

```json
{"type": "haxeon", "request": "launch", "name": "Launch Haxeon (AOT)", "backend": "aot"}
```

The extension runs `haxeon build --aot` (no inlining, `-O0`, full debug information; into `build/<platform>-debug/bin/`)
and starts the platform's debugger with the SDK's printers loaded, so Strings, arrays, maps, enums, objects and `Dynamic`
boxes show as Haxe values. It needs a C compiler, and one of:

| `nativeDebugger` | Needs | Chosen by `"auto"` |
|---|---|---|
| `lldb` | `lldb-dap` on `PATH` (macOS: or Xcode's) | first on Linux and macOS |
| `gdb` | gdb 14 or newer, with Python | when there is no lldb-dap |
| `vsdbg` or `cppvsdbg` | the C/C++ extension (Windows) | first on Windows |

Locals are named as the generated C names them (`v0`, `v1`, ...). Other settings: `debuggerPath`, `program` (debug an
executable built already), `noBuild`, `sourceRoots`, `env`, `stopOnEntry` and `initCommands`. `attach` and apps (a manifest
with `[app]`) are not supported.

### Windows

With the C/C++ extension installed, `"auto"` starts a `cppvsdbg` session with the SDK's `share/debug/haxeon.natvis` as its
`visualizerFile`; `sourceFileMap` entries of the launch configuration are added to the build's, and `initCommands` do not
apply. Natvis shows less than the Python printers do: objects have their C fields (see
[the debugger scripts](../../tools/debug/README.md)).

Without the extension, or when `nativeDebugger` or `debuggerPath` says so, lldb-dap or gdb is used with the SDK's Python
printers. gdb reads no PDB, so it only debugs a program built by a compiler that writes DWARF (MinGW). The `.exe` of
`program` may be left off.

## Build the extension from source

From this directory, run `npm ci && npm run build`, then press F5 to run the Extension Development Host. The
language server and the debug adapter are commands of the `haxeon` that `haxeon.server.path` names, so the extension
contains neither.

## Profile a running program

1. Start the target with `hl --diagnostics PORT application.hl`.
2. Set `haxeon.profiler.port`, then run **Haxeon: Open Realtime Profiler**.

Diagnostics binds to loopback by default. For authenticated profiling, set
`HL_DIAGNOSTICS_TOKEN` in the target environment and run **Haxeon: Set
Diagnostics Token** to store the matching value in VS Code SecretStorage. Public
binding additionally requires `--diagnostics-public` and a configured token.
The token authenticates but does not encrypt HLDI traffic; use an SSH tunnel or
another encrypted transport for profiling across untrusted networks.

The panel includes connect/start/pause/reset controls, sampling-rate selection,
an incremental call tree and flame graph, transport health, hot-reload revision
markers and filtering, and click-to-source navigation.
After a transport failure it reconnects with exponential backoff and marks the
resulting sample gap rather than silently joining unrelated timelines.
