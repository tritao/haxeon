# Errors as values

Use `Result<T, E>` for expected failures callers should handle, like bad input or missing files. Keep exceptions for
bugs like out-of-range indices.

An enum makes a clear error type, because `switch` checks that callers handle every case:

```haxe
import std.text.ParseError;

enum PortError {
	BadNumber(cause:ParseError);
	OutOfRange(value:Int);
}

function parsePort(text:String):Result<Int, PortError> {
	final value = Int.parse(text).mapErr(PortError.BadNumber)?;
	return value < 1 || value > 65535 ? Err(OutOfRange(value)) : Ok(value);
}
```

Postfix `?` unwraps `Ok(value)` or returns `Err(...)` early from the enclosing function. Because `Int.parse` fails with
`ParseError`, `.mapErr(PortError.BadNumber)` wraps it into `PortError` before `?` returns it. Prefix `try expr` does the
same when no `catch` follows.

Use `Result<Void, E>` for operations that succeed with no value, returning `Ok()`:

```haxe
function check(text:String):Result<Void, PortError> {
	parsePort(text)?;
	return Ok();
}
```

Match all cases with `switch`, or transform values with `.map` and `.unwrapOr`. Dropping a `Result` without handling it
is error [E1033](../reference/ERRORS.md#e1033-must-use-value-dropped), so discard intentionally with `_ =`:

```haxe
function describe(text:String):String
	return switch parsePort(text) {
		case Ok(value): 'port $value';
		case Err(BadNumber(_)): 'not a number: "$text"';
		case Err(OutOfRange(value)): '$value is out of range';
	}

function main():Void {
	for (text in ["8080", "abc", "70000"])
		println(describe(text));
	println(parsePort("41").map(value -> value + 1).unwrapOr(0));
	println(check("443").isOk());
	_ = check("oops");
}
```

```text title="Output"
port 8080
not a number: "abc"
70000 is out of range
42
true
```

[Example project](examples/errors/) · [Try in Playground](/playground/?sample=result) · [Language support](../reference/LANGUAGE_SUPPORT.md)
