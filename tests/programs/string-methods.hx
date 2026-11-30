// The String methods the standard library writes in Haxe (std.builtin.StringMethods, ADR 0007 section 21): prefixes and
// suffixes, whitespace, replacement, padding, repetition and lines, with their edges.

function throws(action:Void->Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

function main():Int {
	var text = "haxeon.compiler";
	if (!text.startsWith("haxeon") || text.startsWith("compiler") || !text.startsWith("") || "ha".startsWith("haxeon"))
		return 1;
	if (!text.endsWith(".compiler") || text.endsWith("haxeon") || !text.endsWith("") || "er".endsWith("compiler"))
		return 2;
	if (!"".isEmpty() || " ".isEmpty())
		return 3;
	if (" \t value \r\n".trim() != "value" || "  a b ".trimStart() != "a b " || "  a b ".trimEnd() != "  a b"
		|| " \n\t ".trim() != "" || "plain".trim() != "plain")
		return 4;
	if ("a-b-c".replace("-", "+") != "a+b+c" || "aaaa".replace("aa", "b") != "bb" || "none".replace("x", "y") != "none"
		|| "a.b".replace(".", "") != "ab" || "abab".replace("ab", "abab") != "abababab")
		return 5;
	if (!throws(() -> "abc".replace("", "x")))
		return 6;
	if ("7".padStart(3, "0") != "007" || "7".padStart(3) != "  7" || "7".padEnd(4, ".") != "7..."
		|| "long".padStart(2, "0") != "long" || "7".padStart(4, "ab") != "aba7" || !throws(() -> "7".padStart(3, "")))
		return 7;
	if ("ab".repeat(3) != "ababab" || "ab".repeat(0) != "" || !throws(() -> "ab".repeat(-1)))
		return 8;
	var lines = "one\ntwo\r\n\nfour\n".lines();
	if (lines.length != 4 || lines[0] != "one" || lines[1] != "two" || lines[2] != "" || lines[3] != "four")
		return 9;
	if ("".lines().length != 0 || "single".lines().join("|") != "single" || "\n".lines().join("|") != "")
		return 10;
	return 42;
}
