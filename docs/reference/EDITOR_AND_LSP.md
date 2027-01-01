# Editor, Language Server, and Playground

Haxeon ships one language server implementation (`haxeon lsp`), a VS Code extension, and a WebAssembly browser
playground built from the same compiler services.

## Language server (`haxeon lsp`)

`haxeon lsp` speaks the Language Server Protocol over standard input and output. See [CLI tools](cli/tools.md#lsp) for
invocation details.

```sh
haxeon lsp
haxeon lsp --no-server
```

### Capabilities

| Area | Features |
| --- | --- |
| Diagnostics | Published diagnostics plus pull diagnostics (`textDocument/diagnostic`, `workspace/diagnostic`), cross-file dependencies, and `E1032` when `package.documentation = "required"`. |
| Highlighting | Full semantic tokens with delta updates (23 token types, 10 modifiers). |
| Intelligence | Hover with markdown docs, completion (`.` trigger, resolve with documentation and auto-import edits), signature help (`(` and `,` triggers). |
| Navigation | Go to definition, type definition, implementation, find references, document highlights, document symbols, workspace symbols (`resolveProvider`), call hierarchy, and type hierarchy. |
| Editing & refactoring | Rename with `prepareRename` (refused if the program with unsaved edits fails to type), code actions (`quickfix`, `refactor.extract`, `refactor.rewrite`, `source.organizeImports`). |
| Inline annotations | Inlay hints (in-process analysis attaches clickable type locations), CodeLens (`▶ Run Test` for `@:test` functions). |
| Syntax-only | Folding ranges, document and range formatting (reads `[format]` from `haxeon.toml` or workspace files), selection ranges, and document links. |
| Profiler commands | `haxeon.profiler.*` workspace commands (non-Wasm builds). |

Built-in code actions include:

- **Quick fixes:** apply lint fixes, add missing imports, discard unused `Result` values (`_ = ...`), rename unused bindings
  with `_`, change misspelled identifiers, and add explicit type annotations.
- **Rewrites & refactors:** add missing `switch` cases or a `default` branch, implement missing interface members,
  extract an expression to a local variable, and **Organize imports**.

### Warm check-session reuse

While the compile server from a project's last `haxeon check` is running, `haxeon lsp` routes diagnostics and typed
requests to that warm session, sending unsaved editor buffers as per-request overlays. Later `haxeon check` or
`haxeon build` calls still read the files on disk.

- `haxeon lsp` **never starts** a compile server.
- If no server is running, if `haxeon.toml` changed since the last check, or if a file sits outside the checked program,
  `haxeon lsp` analyzes in its own process.
- Syntax-only requests (folding, formatting, selection ranges, document links) always run in the language server's
  process.
- Pass `--no-server` to disable check-session reuse completely.

## VS Code extension

The extension activates for `.hx` (`haxeon`), `.hxi` (`hxi`), and folders containing `haxeon.toml` or `haxeon.json`.
Put `haxeon` on `PATH` or configure `haxeon.server.path`.

### Key settings

| Setting | Default | Purpose |
| --- | --- | --- |
| `haxeon.server.path` | `"haxeon"` | Executable that runs the language server (restricted in untrusted workspaces). |
| `haxeon.server.args` | `["lsp"]` | Arguments passed to the server (restricted in untrusted workspaces). |
| `haxeon.configuration` | `""` | Active build configuration name or path for multi-project workspaces. |
| `haxeon.trace.server` | `"off"` | LSP wire tracing (`off`, `messages`, `verbose`). |
| `haxeon.profiler.host` | `"127.0.0.1"` | Host for realtime profiler connections. |
| `haxeon.profiler.port` | `6113` | Port for realtime profiler connections. |
| `haxeon.profiler.sampleRate` | `250` | Default profiler sample rate (Hz). |
| `haxeon.profiler.hlprofPath` | `"hlprof-live"` | Path to the capture/report tool (restricted in untrusted workspaces). |

### Test Explorer and snippets

- **Test Explorer:** discovers `@:test` functions and runs them through `haxeon test`. Clicking a `▶ Run Test`
  CodeLens runs that test directly.
- **Snippets:** `.hx` snippets cover types (`struct`, `enum`, `rawenum`, `class`, `interface`), functions and properties
  (`fn`, `afn`, `main`, `test`, `prop`, `privset`), control flow and cleanup (`ifis`, `switch`, `forin`, `forinc`,
  `scoped`, `defer`), and typed serialization (`jenc`, `jdec`, `tdec`).
- **Tasks & problem matcher:** task type `haxeon` supports `build`, `check`, `test`, `lint`, and `fmt`.

### Debugging

Open a folder containing `haxeon.toml`, set a breakpoint in a `.hx` file, and press **F5** (selecting **Haxeon** if
prompted). The extension builds the host development target without inlining and launches the desktop runner or
HashLink VM waiting on a local debug port.

To attach to an already running process:

1. Start the program with `haxeon run --debug-port 6112`.
2. Select a **Haxeon: Attach** configuration using the same `port` (set `cwd`, `program`, and `sourceRoots` if your
   project differs from `build/host/main.hl` and `src`).

> **Platform limits:** The bundled debug adapter runs on x64 and ARM64 Linux, x64 Windows, and Intel macOS — native debugging on
> macOS Apple Silicon is not supported by this adapter. On macOS, both target and debugger require OS debugging
> permissions; on Linux, `ptrace` restrictions can block attach even when F5 launch works.

A launch configuration with `"backend": "aot"` instead compiles the program ahead of time (`haxeon build --aot`) and debugs
it with lldb-dap, gdb or the Visual Studio debugger, with the printers that show Haxe values loaded. See the
[extension's README](../../extensions/vscode/README.md#debug-natively-ahead-of-time).

### Realtime profiler

Start a program with `hl --diagnostics PORT application.hl`, set `haxeon.profiler.port`, and run
**Haxeon: Open Realtime Profiler**. Diagnostics binds to loopback by default. For authenticated connections, set
`HL_DIAGNOSTICS_TOKEN` on the target and store the matching value via **Haxeon: Set Diagnostics Token** (saved in VS
Code SecretStorage).

## Browser Playground

The playground runs Haxeon's own `haxeon-ui` and `haxeon-editor` UI (compiled to WebGL2/WebAssembly) alongside the same
LSP server used on desktop, running inside a background Web Worker with the standard library loaded into an in-memory
filesystem.

### Supported features

- Multi-file workspace tabs and curated starter samples (`?sample=<id>`).
- Live diagnostics, hover types, completions, inlay hints, and syntax highlighting.
- `@:test` CodeLens bar (`▶ Run Test`) above the editor.
- Shareable URLs encoded in `#code=...`, plus `?embed=1` and `?autorun=1` query flags for embedded snippets.
- Compile & run directly to a standalone `wasm32` module inside the worker.

### Shortcuts

| Shortcut | Action |
| --- | --- |
| `Ctrl+Enter` | Compile to `wasm32` and run |
| `Ctrl+Shift+O` | Go to Symbol / Document Outline |
| `F12` | Go to Definition |
| `Shift+F12` | Find References |
| `Ctrl+.` | Quick Fixes / Code Actions |
| `F2` | Rename Symbol |
| `Ctrl+Z` / `Ctrl+Shift+Z` / `Ctrl+Y` | Undo / Redo |
| `Ctrl+/` | Toggle line comment |
| `Ctrl+Shift+K` | Delete line(s) |
| `Ctrl+D` | Select word under cursor |

### WebAssembly sandbox limits

Because both the compiler worker and executed code run inside WebAssembly:

- Files live in an in-memory filesystem; filesystem watchers are unavailable.
- Native shared libraries, OS processes, raw sockets, threads, and `SecureRandom` are unavailable.
- Programs compile for the `wasm32` target inside the browser worker without server round-trips.
