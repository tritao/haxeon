import std.text.Numbers;
import std.text.ParseError;
import std.text.StringBuilder;

// std.text: text built a part at a time, numbers parsed strictly with the reason they are not, and fixed decimals.
function parsesInt(text:String, expected:Int, radix:Int = 10):Bool
	return switch Int.parse(text, radix) {
		case Ok(value): value == expected;
		case Err(_): false;
	}

function main():Int {
	var builder = new StringBuilder();
	builder.append("ab");
	builder.appendChar("c".code);
	builder.append("");
	if (builder.toString() != "abc" || builder.byteLength() != 3)
		return 1;
	builder.append("d");
	if (builder.toString() != "abcd")
		return 2;
	// Characters and slices go into the same buffer.
	var buffer = new std.text.StringBuilder();
	buffer.append("4");
	buffer.append("2");
	buffer.appendChar("!".code);
	buffer.append("xyz".utf8Bytes().drop(1));
	buffer.append("xyz".utf8Bytes().slice(0, 1));
	if (buffer.toString() != "42!yzx" || buffer.byteLength() != 6)
		return 3;

	if (!parsesInt("42", 42) || !parsesInt("-17", -17) || !parsesInt("+8", 8) || !parsesInt("ff", 255, 16)
		|| !parsesInt("-2147483648", -2147483648) || !parsesInt("2147483647", 2147483647) || !parsesInt("Z", 35, 36))
		return 4;
	if (!Int.parse("").match(Err(Empty)) || !invalidAt("-", Int.parse("-"), 1)
		|| !invalidAt(" 1", Int.parse(" 1"), 0)
		|| !invalidAt("12a", Int.parse("12a"), 2)
		|| !Int.parse("2147483648").match(Err(OutOfRange))
		|| !Int.parse("-2147483649").match(Err(OutOfRange))
		|| !invalidAt("1.5", Int.parse("1.5"), 1))
		return 5;
	if (Float.parse("1.5").unwrap() != 1.5 || Float.parse("-.25").unwrap() != -0.25
		|| Float.parse("2.").unwrap() != 2 || Float.parse("1e-3").unwrap() != 0.001
		|| Float.parse("Infinity").unwrap() != Math.POSITIVE_INFINITY
		|| !Math.isNaN(Float.parse("nan").unwrap())
		|| Float.parse("-InFiNiTy").unwrap() != Math.NEGATIVE_INFINITY
		|| Float.parse("+INF").unwrap() != Math.POSITIVE_INFINITY
		|| !Math.isNaN(Float.parse("NaN").unwrap())
		|| !invalidAt("infx", Float.parse("infx"), 0) || !invalidAt("-nan1", Float.parse("-nan1"), 1))
		return 6;
	if (!Float.parse("").match(Err(Empty)) || !invalidAt(".", Float.parse("."), 0)
		|| !invalidAt("1e", Float.parse("1e"), 1)
		|| !invalidAt("2.5px", Float.parse("2.5px"), 3)
		|| !invalidAt(" 1", Float.parse(" 1"), 0) || !Float.parse("1e400").match(Err(OutOfRange)))
		return 7;
	// A position is an index into the text read: its column counts code points.
	if (!invalidAt("é1", Int.parse("é1"), 0) || !invalidAt("1😀", Int.parse("1😀"), 1)
		|| !invalidAt("😀.5é", Float.parse("😀.5é"), 0) || !invalidAt("1.5é", Float.parse("1.5é"), 3))
		return 107;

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
