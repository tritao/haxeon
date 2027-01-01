# Debugger scripts for Haxeon AOT builds

They make gdb, lldb and Visual Studio print Haxe values in a program built ahead of time (`--target=hlc`), instead of the C
structs that hold them, and make gdb and lldb show the calls the Haxe compiler inlined as frames (docs/adr/0026, decisions 5
and 4). A checkout's native build and a release install them in the SDK's
`share/debug/`; here they are in `tools/debug/`.

| File | Debugger |
|---|---|
| `haxeon_gdb.py` | gdb with Python |
| `haxeon_lldb.py` | lldb, lldb-dap |
| `haxeon.natvis` | Visual Studio, the VS Code C/C++ extension |

`haxeon_values.py` decodes the runtime's values and `haxeon_inline.py` the image's table of inlined calls, for both Python
scripts; they must stay beside them.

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

## Inlined calls

A backtrace has two kinds of inlined frames. Calls the C compiler inlined, the debugger shows itself, from the debug
information. Calls the Haxe compiler inlined are the caller's code to the C compiler; the scripts add them from the table
`image.c` puts in the executable, in release builds too.

```
(gdb) bt
#0  Checks.check () at Checks.hx:5
Checks.twice () at Checks.hx:10
hx_Main_step () at Main.hx:8
#1  0x... in hx_Main_attempt () at Main.hx:23
```

gdb prints the number on the first line of a frame only: `frame 0` is `hx_Main_step`, whose arguments and locals these
lines share. `bt -no-filters` shows the C compiler's frames alone. In lldb, `haxeon-bt [COUNT]` is the backtrace with them:

```
(lldb) haxeon-bt
  frame #0: Checks.check [inlined by Haxe] at Checks.hx:5
  frame #0: Checks.twice [inlined by Haxe] at Checks.hx:10
  frame #0: 0x... hx_Main_step at Main.hx:8
```

lldb's own `bt`, and lldb-dap's stack, leave them out. A breakpoint on a line of an inlined function binds in the copies
the debugger picks, not necessarily all of them; break in the C function (`hx_Main_step`) or on the caller's line for the
others. In gdb, where the C compiler also inlined into the function a call that was made from a line the Haxe compiler
copied twice, the column of that call is not known and the first copy's frames show.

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
