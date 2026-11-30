import std.text.Numbers;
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
	if (!Numbers.parseInt("").match(Err(Empty)) || !Numbers.parseInt("-").match(Err(Invalid(1)))
		|| !Numbers.parseInt(" 1").match(Err(Invalid(0)))
		|| !Numbers.parseInt("12a").match(Err(Invalid(2)))
		|| !Numbers.parseInt("2147483648").match(Err(OutOfRange))
		|| !Numbers.parseInt("-2147483649").match(Err(OutOfRange))
		|| !Numbers.parseInt("1.5").match(Err(Invalid(1))))
		return 5;
	if (Numbers.parseFloat("1.5").unwrap() != 1.5 || Numbers.parseFloat("-.25").unwrap() != -0.25
		|| Numbers.parseFloat("2.").unwrap() != 2 || Numbers.parseFloat("1e-3").unwrap() != 0.001
		|| Numbers.parseFloat("Infinity").unwrap() != Math.POSITIVE_INFINITY
		|| !Math.isNaN(Numbers.parseFloat("nan").unwrap()))
		return 6;
	if (!Numbers.parseFloat("").match(Err(Empty)) || !Numbers.parseFloat(".").match(Err(Invalid(0)))
		|| !Numbers.parseFloat("1e").match(Err(Invalid(1)))
		|| !Numbers.parseFloat("2.5px").match(Err(Invalid(3)))
		|| !Numbers.parseFloat(" 1").match(Err(Invalid(0))) || !Numbers.parseFloat("1e400").match(Err(OutOfRange)))
		return 7;

	if (Numbers.fixed(2.5, 0) != "3" || Numbers.fixed(3.14159, 2) != "3.14" || Numbers.fixed(-1.5, 1) != "-1.5"
		|| Numbers.fixed(0.5, 3) != "0.500" || Numbers.fixed(-0.001, 2) != "0.00"
		|| Numbers.fixed(1234567.891, 1) != "1234567.9"
		|| Numbers.fixed(0.07, 2) != "0.07")
		return 8;
	return 42;
}
