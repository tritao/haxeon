# Tools

## lsp

`haxeon lsp` runs the Language Server Protocol server over standard input and output. The VS Code extension starts it
using `haxeon.server.path` and `haxeon.server.args` (see [Editor and LSP](../EDITOR_AND_LSP.md)).

```sh
haxeon lsp
haxeon lsp --no-server
```

| Option | Effect |
| --- | --- |
| `--no-server` | Answer every request in the language server's own process instead of reusing the compile server from `haxeon check`. |

### Warm check-session reuse

- **Served from `haxeon check`:** while the compile server from the project's last `haxeon check` is running, it answers
  diagnostics (published and pulled) and typed requests: hover, completion, definitions and type definitions, document
  and workspace symbols, signature help, highlights, semantic tokens, code actions, inlay hints, references,
  implementations, rename, and call and type hierarchies. Unsaved editor text is sent as an overlay for that request
  only, so later checks and builds still read files on disk.
- **Required documentation:** when `package.documentation = "required"`, diagnostics include undocumented public
  declarations (`E1032`), matching `haxeon check`.
- **Rename safety:** rename is refused while the program with the unsaved text fails to type.
- **Fallback:** `haxeon lsp` never starts a compile server. If none is running, if the manifest changed since the last
  check, or if a file sits outside the checked program, `haxeon lsp` analyses in its own process with the same
  diagnostics.
- **Syntax-only features:** folding ranges, selection ranges, formatting and document links always run in the language
  server's process.

Those features, and everything for `.hxon` documents, answer on threads of their own, each of the text with every edit sent before
the request, so they do not wait while the server analyses. Only where the answer depends on the project, a link or a text with
`#if`, does a request wait until the server has loaded a document's project.

Of what it analyses itself, the server keeps the three projects used last, though their documents are closed: going back to one
types nothing again but what changed, and an edit of a library reaches each. `--warm-projects=N` sets another number. When its
heap passes 1.5 GB, each switch of project also lets go of the one used longest ago.

The semantic tokens of a document whose program is not analysed yet come at once from its text alone; the server asks the client
for a refresh (`workspace/semanticTokens/refresh`) when the analysis has the full ones. For a client that sets
`augmentsSyntaxTokens`, as VS Code does, they leave out keywords, comments, strings, numbers and operators, which its grammar
colours. An error in a body does not slow the edits after it: only the bodies that changed or have errors are typed again.

For an HXON document (`.hxon`) the server needs neither a compiler nor a project. It reads the document with the files it
imports, open ones as the editor holds them, and a file others import as part of those. It gives:

- diagnostics: syntax, imports, and what the schema does not allow, in the file each is in;
- definitions, from an `#id` to its block and from an `import` to its file;
- rename of an `#id` with every reference in every document that has the block, or a refusal while one of them does not parse;
- hovers: a reference's block, a field's type, allowed values, description and where its value is set, and on a block's kind
  all its fields with the values that come from `defaults` or the schema;
- completion of block kinds, fields, listed values and `#id`s of the kind a field refers to, also while the text does not parse;
- formatting, as `haxeon fmt`.

The schema is `NAME.schema.hxon` beside `NAME.hxon`, else the nearest one in the workspace whose root is the document's:
any `*.schema.hxon`, or the `input` of a manifest's `[[generate]]`. Units and functions belong to the host, so a value
that depends on them is not judged. A document without a schema has only its syntax and `#id`s checked.

## debug-adapter

`haxeon debug-adapter` debugs a project's program with the Debug Adapter Protocol, over standard input and output. The VS Code
extension starts it with the `haxeon` that `haxeon.server.path` names; another editor's DAP client can start it the same way.

It answers `launch`, which runs the project with `haxeon run` and the debugger waiting, and `attach`, to a program started with
`haxeon run --debug-port PORT`. The guide in `extensions/vscode/README.md` describes both. It runs on x64 and ARM64
Linux, x64 Windows and Intel macOS, and debugs programs on the VM, not executables built ahead of time.

## ffi

### import

Imports C or C++ headers as HXI ([C_HEADER_FFI.md](../C_HEADER_FFI.md)); project `ffi` recipes run this during builds.
Relative paths resolve against the current working directory.

```sh
haxeon ffi import [--manifest=<file>] --target=<triple> --output=<file> [options] <header>
```

Common options: `--language=c|c++`, `--cxx-profile=default|direct|virtual`, `--std=<standard>`, `--clang=<path>`,
`--cxx-trivial-values`, `--cxx-lifetimes`, `--cxx-virtual`, `--cxx-thunks=<file>`, `--cxx-owned=<factory>=<release>`,
`--cxx-select=<qualified-declaration>`, `--library=<name>`, `--interface=<name>`, `--haxe-output-dir=<dir>`,
`--haxe-source-manifest=<file>`, `--depends=<interface>`, `--include=<dir>`, `--define=<name[=value]>`,
`--compile-commands=<path>`, `--source-label=<path>`, `--exclude-header=<path>`.

### audit

Imports one public header for multiple targets and compares their C ABIs.

```sh
haxeon ffi audit --target=<triple> --target=<triple> [options] <header>
```

Key options: `--profile=portable|portable-abi64|portable-abi32`, `--format=text|json`, `--output=<file>`,
`--library=<name>`, `--interface=<name>`, `--depends=<interface>`, `--dependency-hxi=<path>`, `--include=<dir>`,
`--define=<name[=value]>`, `--source-label=<path>`, `--exclude-header=<path>`, `--inputs-sha256=<hex>`.

### sync

Regenerates or checks `[[ffi.audit]]` HXI outputs across a project or workspace.

```sh
haxeon ffi sync [--check] [--force] [--project PATH | --workspace PATH]
```

### check

Validates one or more `.hxi` interface files against a target ABI profile.

```sh
haxeon ffi check [--profile=portable-abi64|portable-abi32] <interface.hxi>...
```

### project

Prints the Haxe declarations projected from `.hxi` interfaces (and optional `.hxmap` projections); `--calls` includes
generated dispatch details.

```sh
haxeon ffi project [--profile=portable-abi64|portable-abi32] [--projection=FILE.hxmap]... [--module=NAME] [--calls] <interface.hxi>...
```

## heap

`haxeon heap inspect` reads a HashLink heap snapshot ([Profiling](../PROFILING.md)). `haxeon heap allocations FILE [--top N]`
ranks where a program allocates, from an allocation census: the sites of its own code by sampled bytes and by samples, and
each type by exact count and bytes. A census of the compiler is also summed by compile phase.

## hl-stat

`haxeon hl-stat MODULE` reports what a HashLink module (`.hl`) is made of: the bytes of each part (strings, types,
globals and natives, function instructions, debug lines, debug sections) and its function, instruction and register
counts. It answers "why is my module big or slow to load": HashLink compiles every instruction of a module when it loads
it, so instruction counts are start-up time. It reads modules stock Haxe wrote too, and a module of sections (HLB 9) as
the loader links it.

| Option | Prints |
| --- | --- |
| `--ops [N]` | The N most frequent opcodes (30) |
| `--top N` | The N largest functions, with instruction and register counts |
| `--dump NAME [--index I]` | One function's instructions, NAME as `--top` prints it; `--index` picks one of several |
| `--around OPCODE` | The opcodes before and after OPCODE (`OSwitch` or `Switch`), by count |
| `--sections` | The debug sections and their sizes |
| `--link OUT` | Writes the HLB 11 module a module of sections links into, instead of a report |

```sh
haxeon hl-stat out/app.hl --ops 20 --top 10
haxeon hl-stat out/app.hl --dump Main.main
```

## identity-path

Reports why the code identity of module `FROM` depends on module `TO`.

```sh
haxeon identity-path [--project PATH] [build options] FROM TO
```

It compiles the project to a temporary output with `HAXEON_IDENTITY_GRAPH` set so the compiler writes the import graph
used to compute code identities, then prints:

- how many modules `FROM`'s identity closure covers (including itself),
- the shortest import path from `FROM` to `TO` (edge count and `A -> B` chain), and
- every module reachable from `FROM` that imports `TO` directly.

Accepted build options: `--project`, `--target`, `--build-mode`, `--define`, `--device`, and `--jobs`. If the program
does not read code identities (`std.build.CodeIdentity`), no graph is produced and the command exits with status 1.

## dev

`haxeon dev` runs the commands for working on Haxeon itself. It runs only from a Haxeon checkout and says so elsewhere.

## version

`haxeon --version` (or `haxeon version`) prints the CLI’s version, the checkout commit its compiler is built from and
the HashLink version, as `haxeon 0.3.0 (compiler 7970f0eaaa86, HashLink 2.0.0)`.

## help

See [Help](../CLI.md#help) for the ways to request command help.
