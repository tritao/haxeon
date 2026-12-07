import std.text.Numbers;
import std.text.ParseError;
import std.text.StringBuilder;

// std.text: text built a part at a time, numbers parsed strictly with the reason they are not, and fixed decimals.
function parsesInt(text:String, expected:Int, radix:Int = 10):Bool
	return switch Numbers.parseInt(text, radix) {
		case Ok(value): value == expected;
		case Err(_): false;
	}


function main():Int {
	var builder = new StringBuilder();
	builder.append("ab");
	builder.appendChar("c".code);
	builder.append("");
	if (builder.toString() != "abc" || builder.length != 3)
		return 1;
	builder.append("d");
	if (builder.toString() != "abcd")
		return 2;
	// Haxe's StringBuf is the same buffer under Haxe's names.
	var buffer = new StringBuf();
	buffer.add(4);
	buffer.add("2");
	buffer.addChar("!".code);
	buffer.addSub("xyz", 1);
	buffer.addSub("xyz", 0, 1);
	if (buffer.toString() != "42!yzx" || buffer.length != 6)
		return 3;

	if (!parsesInt("42", 42) || !parsesInt("-17", -17) || !parsesInt("+8", 8) || !parsesInt("ff", 255, 16)
		|| !parsesInt("-2147483648", -2147483648) || !parsesInt("2147483647", 2147483647) || !parsesInt("Z", 35, 36))
		return 4;
	if (!Numbers.parseInt("").match(Err(Empty)) || !invalidAt("-", Numbers.parseInt("-"), 1)
		|| !invalidAt(" 1", Numbers.parseInt(" 1"), 0)
		|| !invalidAt("12a", Numbers.parseInt("12a"), 2)
		|| !Numbers.parseInt("2147483648").match(Err(OutOfRange))
		|| !Numbers.parseInt("-2147483649").match(Err(OutOfRange))
		|| !invalidAt("1.5", Numbers.parseInt("1.5"), 1))
		return 5;
	if (Numbers.parseFloat("1.5").unwrap() != 1.5 || Numbers.parseFloat("-.25").unwrap() != -0.25
		|| Numbers.parseFloat("2.").unwrap() != 2 || Numbers.parseFloat("1e-3").unwrap() != 0.001
		|| Numbers.parseFloat("Infinity").unwrap() != Math.POSITIVE_INFINITY
		|| !Math.isNaN(Numbers.parseFloat("nan").unwrap())
		|| Numbers.parseFloat("-InFiNiTy").unwrap() != Math.NEGATIVE_INFINITY
		|| Numbers.parseFloat("+INF").unwrap() != Math.POSITIVE_INFINITY
		|| !Math.isNaN(Numbers.parseFloat("NaN").unwrap())
		|| !invalidAt("infx", Numbers.parseFloat("infx"), 0) || !invalidAt("-nan1", Numbers.parseFloat("-nan1"), 1))
		return 6;
	if (!Numbers.parseFloat("").match(Err(Empty)) || !invalidAt(".", Numbers.parseFloat("."), 0)
		|| !invalidAt("1e", Numbers.parseFloat("1e"), 1)
		|| !invalidAt("2.5px", Numbers.parseFloat("2.5px"), 3)
		|| !invalidAt(" 1", Numbers.parseFloat(" 1"), 0) || !Numbers.parseFloat("1e400").match(Err(OutOfRange)))
		return 7;
	// A position is an index into the text read: its column counts code points.
	if (!invalidAt("é1", Numbers.parseInt("é1"), 0) || !invalidAt("1😀", Numbers.parseInt("1😀"), 1)
		|| !invalidAt("😀.5é", Numbers.parseFloat("😀.5é"), 0) || !invalidAt("1.5é", Numbers.parseFloat("1.5é"), 3))
		return 107;
	#if !wasm
	if (!parsesInPlace(["12345", "-80000000", "+7fffffff", "ff", "", "-", "12g", "80000000"],
		["12345", "1.5e-3", "-.25", "Infinity", "nan", "", ".", "1e", "2.5px", "1e400"]))
		return 108;
	#end

	if (Numbers.fixed(2.5, 0) != "3" || Numbers.fixed(3.14159, 2) != "3.14" || Numbers.fixed(-1.5, 1) != "-1.5"
		|| Numbers.fixed(0.5, 3) != "0.500" || Numbers.fixed(-0.001, 2) != "0.00"
		|| Numbers.fixed(1234567.891, 1) != "1234567.9"
		|| Numbers.fixed(0.07, 2) != "0.07"
		|| Numbers.fixed(0.1, 20) != "0.10000000000000000555"
		|| Numbers.fixed(590295810358705651712.0, 2) != "590295810358705651712.00"
		|| Numbers.fixed(9.9999999999, 3) != "10.000"
		|| Numbers.fixed(999999999.5, 0) != "1000000000")
		return 8;
	return 42;
}

/** Whether `result` failed as `Invalid` at the code point `column` of `text`. */
function invalidAt<T>(text:String, result:Result<T, ParseError>, column:Int):Bool
	return switch result {
		case Err(Invalid(at)): text.slice(text.startIndex(), at).codePointCount() == column;
		default: false;
	};

/**
 * Whether parsing `ints` in base 16 and `floats`, numbers and not, allocates nothing: a parse reads its text in place, and its
 * error is an inline value, though this program unwraps results, which prints their errors.
 */
function parsesInPlace(ints:Array<String>, floats:Array<String>):Bool {
	std.memory.Collector.startCensus(0);
	var before = std.memory.Collector.allocatedBytes(), sum = 0.0;
	for (index in 0...ints.length)
		sum += Numbers.parseInt(ints[index], 16).unwrapOr(0);
	for (index in 0...floats.length)
		sum += Numbers.parseFloat(floats[index]).unwrapOr(0);
	var allocated = std.memory.Collector.allocatedBytes() - before;
	std.memory.Collector.stopCensus();
	return allocated == 0 && sum != 0;
}
