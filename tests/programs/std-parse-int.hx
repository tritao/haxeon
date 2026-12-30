// Std.parseInt as Haxe's: null without digits, decimal unless "0x", leading spaces and a sign, trailing text ignored.
import runtime.NumberText;

function main():Int {
	if (NumberText.parseIntPrefix("x") != null || NumberText.parseIntPrefix("") != null
		|| NumberText.parseIntPrefix("-") != null || NumberText.parseIntPrefix(" ") != null)
		return 1;
	if (NumberText.parseIntPrefix("12abc") != 12 || NumberText.parseIntPrefix("  7") != 7
		|| NumberText.parseIntPrefix("-3") != -3 || NumberText.parseIntPrefix("+4") != 4)
		return 2;
	if (NumberText.parseIntPrefix("010") != 10 || NumberText.parseIntPrefix("0x1F") != 31
		|| NumberText.parseIntPrefix("0X10") != 16
		|| NumberText.parseIntPrefix("0x") != 0)
		return 3;
	return 42;
}
