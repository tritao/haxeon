// The prelude is what every module sees last (ADR 0007, section 2): a program's own declaration of a prelude name is the one
// its modules mean, and the prelude's stays reachable by its full name.

/** A program's own `Result`, which shadows the prelude's in this module. */
import runtime.NumberText;
import std.Exception;

enum Result {
	Pass;
	Fail(reason:String);
}

struct Point implements Equatable {
	public final x:Int;

	public function new(x:Int) {
		this.x = x;
	}
}

function check(value:Int):Result
	return value > 0 ? Pass : Fail("not positive");

function parse(text:String):std.Result<Int, String> {
	var value = NumberText.parseIntPrefix(text);
	return value == null ? Err('not a number: $text') : Ok(value);
}

function main():Int {
	if (!check(1).match(Pass) || !check(0).match(Fail("not positive")))
		return 1;
	if (parse("12").unwrapOr(0) != 12 || parse("x").isOk())
		return 2;
	if (new Point(1) != new Point(1))
		return 3;
	try {
		throw new Exception("thrown");
	} catch (error:Exception) {
		if (error.message != "thrown")
			return 4;
	}
	return 42;
}
