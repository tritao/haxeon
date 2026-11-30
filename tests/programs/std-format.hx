import std.text.Format;

// std.text.Format and String padding: text to a width, and numbers written for people.
function main():Int {
	if ("7".padStart(3) != "  7" || "7".padStart(3, "0") != "007"
		|| "long".padStart(2) != "long")
		return 1;
	if ("ab".padEnd(4) != "ab  " || "ab".padEnd(5, "-=") != "ab-=-"
		|| Format.center("ab", 5) != " ab  ")
		return 2;
	if (Format.grouped(1234567) != "1,234,567" || Format.grouped(-1000) != "-1,000" || Format.grouped(999) != "999"
		|| Format.grouped(0) != "0" || Format.grouped(1234567, "_") != "1_234_567")
		return 3;
	if (Format.hex(255) != "ff" || Format.hex(255, 4) != "00ff" || Format.hex(0) != "0" || Format.hex(-1) != "ffffffff")
		return 4;
	var failed = false;
	try
		"x".padStart(3, "")
	catch (_:Exception)
		failed = true;
	var row = "name".padEnd(6) + "|" + '${42}'.padStart(4);
	return failed && row == "name  |  42" ? 42 : 5;
}
