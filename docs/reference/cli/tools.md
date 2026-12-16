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
