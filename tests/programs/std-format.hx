import std.text.Format;

// std.text.Format: text to a width, and numbers written for people.
function main():Int {
	if (Format.padStart("7", 3) != "  7" || Format.padStart("7", 3, "0") != "007"
		|| Format.padStart("long", 2) != "long")
		return 1;
	if (Format.padEnd("ab", 4) != "ab  " || Format.padEnd("ab", 5, "-=") != "ab-=-"
		|| Format.center("ab", 5) != " ab  ")
		return 2;
	if (Format.grouped(1234567) != "1,234,567" || Format.grouped(-1000) != "-1,000" || Format.grouped(999) != "999"
		|| Format.grouped(0) != "0" || Format.grouped(1234567, "_") != "1_234_567")
		return 3;
	if (Format.hex(255) != "ff" || Format.hex(255, 4) != "00ff" || Format.hex(0) != "0" || Format.hex(-1) != "ffffffff")
		return 4;
	var failed = false;
	try
		Format.padStart("x", 3, "")
	catch (_:Exception)
		failed = true;
	var row = Format.padEnd("name", 6) + "|" + Format.padStart('${42}', 4);
	return failed && row == "name  |  42" ? 42 : 5;
}
