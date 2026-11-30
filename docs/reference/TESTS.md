# Tests

A package keeps its tests in a project of their own, `tests/haxeon.toml` beside its manifest. A test is a function at the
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
| `Expect.throws(action)` | `action` to throw, answering what it threw |
| `Expect.fail(message)` | nothing: it records a failure |

A fixture is a function the test calls, and what must be released is a scoped `Disposable`: there are no setup or
teardown hooks.

## The report

`haxeon test` prints each failed test with its failures, then a count, and exits with 1 when a test failed:

```text
FAIL parsing.Lines.rejectsAnEmptyLine
  tests/src/parsing/Lines.hx:9: expected Empty, got Truncated
2 passed, 1 failed
```

A tests project that names an `entry` runs that program instead, whose exit status is the result; `std.test.TestRun`
runs a list of `TestCase`s for one that wants to choose its tests itself.
