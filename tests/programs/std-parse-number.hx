// Std.parseInt follows HashLink (null without digits, "0x" for hexadecimal, otherwise decimal); Std.parseFloat follows strtod.
function main():Int {
	if (Std.parseInt("42") != 42 || Std.parseInt(" -12x") != -12 || Std.parseInt("0x1F") != 31
		|| Std.parseInt("010") != 10)
		return 1;
	if (Std.parseInt("") != null || Std.parseInt("abc") != null || Std.parseInt("+7") != 7)
		return 2;
	if (Std.parseFloat("1.25") != 1.25 || Std.parseFloat("-3.5e2") != -350 || Std.parseFloat("  2.5E-3") != 0.0025)
		return 3;
	if (Std.parseFloat(".5") != 0.5 || Std.parseFloat("7.") != 7 || Std.parseFloat("12px") != 12)
		return 4;
	if (!Math.isNaN(Std.parseFloat("abc")) || !Math.isNaN(Std.parseFloat(""))
		|| Std.parseFloat("-inf") != Math.NEGATIVE_INFINITY)
		return 5;
	// Correctly rounded past the exact fast path: long digit strings, halfway ties, subnormals and the edges of the range.
	if (Std.parseFloat("99999999999999999999") != 1e20 || Std.parseFloat("9007199254740993") != 9007199254740992.0
		|| Std.parseFloat("9007199254740993.0000000001") != 9007199254740994.0
		|| Std.parseFloat("2.2250738585072011e-308") != 2.2250738585072011e-308
		|| Std.parseFloat("2.4703282292062327e-324") != 0 || Std.parseFloat("2.4703282292062328e-324") != 5e-324
		|| Std.parseFloat("1.7976931348623158e308") != 1.7976931348623157e308
		|| Std.parseFloat("1.7976931348623159e308") != Math.POSITIVE_INFINITY || Std.parseFloat("1e23") != 1e23
		|| Std.parseFloat("1" + [for (_ in 0...900) "9"].join("")) != Math.POSITIVE_INFINITY
		|| Std.parseFloat("1.00000000000000011102230246251565404236316680908203125" + [for (_ in 0...900) "0"].join("")
		+ "1")
		!= 1.0000000000000002)
		return 6;
	return 42;
}
