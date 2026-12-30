// Std.parseInt follows HashLink (null without digits, "0x" for hexadecimal, otherwise decimal); Std.parseFloat follows strtod.
import runtime.NumberText;

function main():Int {
	if (NumberText.parseIntPrefix("42") != 42 || NumberText.parseIntPrefix(" -12x") != -12
		|| NumberText.parseIntPrefix("0x1F") != 31
		|| NumberText.parseIntPrefix("010") != 10)
		return 1;
	if (NumberText.parseIntPrefix("") != null || NumberText.parseIntPrefix("abc") != null
		|| NumberText.parseIntPrefix("+7") != 7)
		return 2;
	if (NumberText.parseFloat("1.25") != 1.25 || NumberText.parseFloat("-3.5e2") != -350
		|| NumberText.parseFloat("  2.5E-3") != 0.0025)
		return 3;
	if (NumberText.parseFloat(".5") != 0.5 || NumberText.parseFloat("7.") != 7 || NumberText.parseFloat("12px") != 12)
		return 4;
	if (!Math.isNaN(NumberText.parseFloat("abc")) || !Math.isNaN(NumberText.parseFloat(""))
		|| NumberText.parseFloat("-inf") != Math.NEGATIVE_INFINITY)
		return 5;
	// Correctly rounded past the exact fast path: long digit strings, halfway ties, subnormals and the edges of the range.
	if (NumberText.parseFloat("99999999999999999999") != 1e20
		|| NumberText.parseFloat("9007199254740993") != 9007199254740992.0
		|| NumberText.parseFloat("9007199254740993.0000000001") != 9007199254740994.0
		|| NumberText.parseFloat("2.2250738585072011e-308") != 2.2250738585072011e-308
		|| NumberText.parseFloat("2.4703282292062327e-324") != 0
		|| NumberText.parseFloat("2.4703282292062328e-324") != 5e-324
		|| NumberText.parseFloat("1.7976931348623158e308") != 1.7976931348623157e308
		|| NumberText.parseFloat("1.7976931348623159e308") != Math.POSITIVE_INFINITY
		|| NumberText.parseFloat("1e23") != 1e23
		|| NumberText.parseFloat("1" + [for (_ in 0...900) "9"].join("")) != Math.POSITIVE_INFINITY
		|| NumberText.parseFloat("1.00000000000000011102230246251565404236316680908203125"
		+ [for (_ in 0...900) "0"].join("")
		+ "1")
		!= 1.0000000000000002)
		return 6;
	return 42;
}
