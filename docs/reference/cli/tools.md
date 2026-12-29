# Tools

## lsp

`haxeon lsp` is the Language Server Protocol server, over standard input and output; the VS Code extension starts it
(`haxeon.server.path` and `haxeon.server.args`).

Its diagnostics of a project's files (published, and pulled for a document or the workspace), and every request that reads the
typed program (hover, completion, definitions and type definitions, document and workspace symbols, signature help, highlights,
semantic tokens, code actions, inlay hints, references, implementations, rename, and call and type hierarchies) come from the
compile server of the project's last `haxeon check` while that server runs: the warm session the check keeps answers them, with
the editor's unsaved text sent along for that request only, so a check or build afterwards still reads the files on disk. For a
package that requires its documentation (`package.documentation = "required"`), those diagnostics include each undocumented
public declaration (E1032), as the check reports it. A rename is refused while the program, with that text, does not type. The
language server never starts a compile server; without one, for a project whose manifest changed since the check, and for a file
outside the check's program, it analyses in its own process, with the same diagnostics. The features that read only syntax
(folding, selection ranges, formatting, document links) always do. `--no-server` keeps every request in its process.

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
`haxeon run --debug-port PORT`. The guide in `extensions/vscode/README.md` describes both. It runs on x64 Linux,
Windows and Intel macOS, and debugs programs on the VM, not executables built ahead of time.

## ffi

### import

`haxeon ffi import ...` imports C and C++ headers as HXI ([C_HEADER_FFI.md](../C_HEADER_FFI.md)); a project's `ffi`
recipes run it during the build.

`haxeon ffi import` resolves relative paths against the directory it is run from, like every other command.

### audit

`haxeon ffi audit ...` imports one public header for several targets and compares their C ABIs.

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

## dev

`haxeon dev` runs the commands for working on Haxeon itself. It runs only from a Haxeon checkout and says so elsewhere.

## version

`haxeon --version` (or `haxeon version`) prints the CLI’s version, the checkout commit its compiler is built from and
the HashLink version, as `haxeon 0.3.0 (compiler 7970f0eaaa86, HashLink 2.0.0)`.

## help

See [Help](../CLI.md#help) for the ways to request command help.
