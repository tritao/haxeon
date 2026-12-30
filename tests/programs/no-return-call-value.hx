// A call to a @:noReturn function where a value of another type is expected: the fallback of `??`, a branch of a
// conditional, an argument. Its declared result is Dynamic; the place takes an Int.
import runtime.NumberText;
import std.Exception;

@:noReturn
function fail(message:String):Dynamic
	throw new Exception(message);

function parse(text:String):Int {
	var number = NumberText.parseIntPrefix(text) ?? fail('not a number: $text');
	return number + 1;
}

function pick(take:Bool, value:Int):Int
	return take ? value : fail("not taken");

function twice(value:Int):Int
	return value * 2;

function main():Int {
	var total = parse("20") + pick(true, 10) + twice(5);
	try {
		parse("x");
		return 1;
	} catch (_:Exception) {}
	try {
		pick(false, 1);
		return 2;
	} catch (_:Exception) {}
	try {
		twice(fail("argument"));
		return 3;
	} catch (_:Exception) {}
	return total + 1;
}
