# Debugger scripts for Haxeon AOT builds

They make gdb, lldb and Visual Studio print Haxe values in a program built ahead of time (`--target=hlc`), instead of the C
structs that hold them (docs/adr/0026, decision 5). A checkout's native build and a release install them in the SDK's
`share/debug/`; here they are in `tools/debug/`.

| File | Debugger |
|---|---|
| `haxeon_gdb.py` | gdb with Python |
| `haxeon_lldb.py` | lldb, lldb-dap |
| `haxeon.natvis` | Visual Studio, the VS Code C/C++ extension |

`haxeon_values.py` decodes the runtime's values for both Python scripts and must stay beside them.

## Variables need a development build

A release build compiles its C with `-g1`, which keeps lines and inline frames, for backtraces, and no variables or types. A
development build keeps everything: `haxeon build --aot` (a console program, into `build/<platform>-debug/bin/`),
`haxeon dev aot --development`, or `haxeon_add_c_executable(... DEVELOPMENT)` in a `CMakeLists.txt`.

`haxeon build --aot` compiles the Haxe without inlining; with the other two, pass the compiler `--no-inline` to keep every
function a frame. The variables are C locals and parameters, named as the generated C names them (`v0`, `v1`, ...).

The VS Code extension does all of this, and loads these scripts: a launch configuration with `"backend": "aot"`. On
Windows it gives the Visual Studio debugger (`cppvsdbg`) `haxeon.natvis`, so nothing below needs setting up by hand.

The generated `#line` directives name a source relative to its source root, so a debugger started by hand is told the roots:
`directory PATH` in gdb, `settings append target.source-map BUILD_DIRECTORY PATH` in lldb.

## gdb

```sh
gdb -ex "source out/sdk/share/debug/haxeon_gdb.py" ./app
```

or, in `~/.gdbinit` or a project's `.gdbinit`, `source /path/to/haxeon_gdb.py`. Then:

```
(gdb) print v0
$1 = "héllo"
(gdb) print v3
$2 = Array<Int>(length=3) = {1, 2, 3}
(gdb) print v10
$3 = Shape.Circle(2.5, "c") = {2.5, "c"}
```

`set print elements N` bounds how much of a string or array is shown. `print /r value` shows the raw C value.

## lldb

```
(lldb) command script import /path/to/haxeon_lldb.py
```

or put that line in `~/.lldbinit`. `frame variable -R` shows the raw C values. In lldb-dap, add it to the launch
configuration's `initCommands`.

## Visual Studio and VS Code

Add `haxeon.natvis` to the Visual Studio project (Add > Existing Item), or copy it to
`%USERPROFILE%\Documents\Visual Studio 2022\Visualizers\`. In VS Code, name it in a `cppvsdbg` or `cppdbg` launch
configuration:

```json
"visualizerFile": "${workspaceFolder}/path/to/haxeon.natvis"
```

Natvis cannot express everything the scripts do: objects show their C fields (`f0`, `f1`), a map shows as its object, and
`Bytes`, which generated code declares `void *`, is watched as `(hx_bytes*)value` where the program has that type.

## What is decoded

Strings, `Bytes`, arrays, `Map`/`HashMap`, objects with their field names, anonymous structures, enums with their parameters,
`Null<T>` and `Dynamic` boxes, and closures. Values the C compiler or Haxeon split up have no storage to decode: a
`Null<Int>` parameter passed as a flag and a value shows as those two. An array of `@:value` structs shows its length alone,
as the runtime records no layout of its elements. Memory that is not a value (an uninitialized local, a freed object) shows
as the debugger would show it without the scripts.
