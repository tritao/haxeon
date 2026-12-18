# Tests

A package keeps its tests in a project of their own, `tests/haxeon.toml` or `tests/haxeon.json`. A test is a function at the
top of a module there, marked `@:test`, that takes no arguments and answers nothing. `haxeon test` finds them and runs
them, by module and in the order they are written.

```toml
version = 1
sourceRoots = ["src"]
target = "host"

[package]
name = "parser-tests"
```

```haxe
package parsing;

import std.test.Expect;

@:test function readsANumber():Void
	Expect.equal(Expect.ok(Parser.parse("42")), 42);

@:test function rejectsAnEmptyLine():Void
	Expect.equal(Expect.err(Parser.parse("")), ParseError.Empty);

@:test function readsEveryLine():Void {
	var lines = "1\n2\n3".lines();
	Expect.equal(lines.length, 3);
	Expect.that(lines.all(line -> Parser.parse(line).isOk()), "every line parses");
}
```

```sh
haxeon test                          # every test
haxeon test -- --filter readsANumber # the tests whose module.function holds the text
haxeon test -- --timeout 600         # let each test run up to ten minutes (0: without limit)
haxeon test --target wasm32          # build the tests for wasm32 (or wasm-gc) and run them under Node
haxeon test --no-inline              # compile without inlining, to check the tests do not rely on it
```

## What a test expects

`std.test.Expect` checks a test's values. An expectation that does not hold records a failure, at the file and line it
was written, and the test goes on, so one run shows every failure in it. A test fails when one of its expectations does
or it throws; the next test runs either way.

| Call | Expects |
| --- | --- |
| `Expect.that(condition, message)` | `condition` to hold; `message` says what it means |
| `Expect.equal(actual, expected)` | the two to be `==` (an `Equatable` value); a failure writes both |
| `Expect.ok(result)`, `Expect.err(result)` | a `Result` to be `Ok` or `Err`, answering its value or error (null when not) |
| `Expect.throws(action)` | `action` to throw, returning the caught `Exception` or null if nothing was thrown |
| `Expect.noAllocations(name, action)` | no allocation during `action`; on failure, writes `build/NAME-census.json`. On Wasm the action runs without measuring allocations |
| `Expect.fail(message)` | nothing: it records a failure |

A fixture is a function the test calls, and what must be released is a scoped `Disposable`: there are no setup or
teardown hooks.

## How tests run

The tests run in one process, one after another on its main thread, in the tests project's directory: a test finds the
package's files by paths relative to it (`../assets/...`). Nothing else runs while a test does, so a test may measure what
the process does, such as what it allocates. The process loads the native libraries of the packages the tests project
depends on, as `haxeon run` does for a program.

A test still running after `--timeout` seconds (120 unless given) ends the run: nothing can stop a test that hangs, so the
report names it and the process exits with 1.

With `--target wasm32` or `--target wasm-gc` the tests are a Wasm module that Node runs with the shipped host
(`node` must be on PATH). [Files](FILES.md) use the module's in-memory filesystem, not the host's files.
There are no child processes or native libraries: the packages' native code is not built,
and calling a native function fails the test that called it. A test that needs any of them is left out of a Wasm build by
conditional compilation:

```haxe
// Opens a window; a Wasm test run has no native libraries.
#if !wasm
@:test function opensAWindow():Void { ... }
#end
```

A Wasm module reads no command line, so `--filter TEXT` is written into it when it is built, and it takes no time limit.

A test that opens a window needs a display. On a Linux machine without one, run the tests under a virtual X server
(`xvfb-run -a haxeon test`); a test that does not open a window needs none.

## The report

`haxeon test` prints each failed test with its failures, then a count, and exits with 1 when a test failed:

```text
FAIL parsing.Lines.rejectsAnEmptyLine
  tests/src/parsing/Lines.hx:9: expected Empty, got Truncated
2 passed, 1 failed
```

A tests project that names an `entry` runs that program instead, whose exit status is the result; `std.test.TestRun`
runs a list of `TestCase`s for one that wants to choose its tests itself.
