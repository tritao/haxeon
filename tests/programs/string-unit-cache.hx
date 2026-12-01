// The count of UTF-16 units a string holds on Wasm from when it is made (added up for a join, known for a literal, a
// substring or a number, counted for text from bytes or a split part) gives the answers a scan would, ASCII or not.
function main():Int {
	var ascii = "abc", accented = "é🙂", joined = ascii + accented;
	if (joined.length != 6 || joined.charCodeAt(3) != 0xE9 || joined.charCodeAt(4) != 0xD83D
		|| joined.charCodeAt(5) != 0xDE42)
		return 1;
	if (joined.substring(3, 4) != "é" || joined.indexOf("🙂") != 4 || joined.indexOf("c") != 2)
		return 2;
	var twice = joined + joined;
	if (twice.length != 12 || twice.lastIndexOf("é") != 9 || twice.charAt(6) != "a")
		return 3;
	var number = Std.string(-42) + "x";
	if (number.length != 4 || number.charAt(3) != "x" || number.indexOf("2") != 2)
		return 4;
	var decoded = haxe.io.Bytes.ofString("über").toString();
	if (decoded.length != 4 || decoded.charCodeAt(0) != 0xFC || decoded.substring(1) != "ber")
		return 5;
	var plain = "hello world";
	if (plain.substring(6) != "world" || plain.indexOf("o", 5) != 7 || plain.charCodeAt(10) != "d".code
		|| plain.lastIndexOf("o") != 7)
		return 6;
	// A count cached from one string must not leak to another made from it.
	var head = plain.length, mixed = plain + "ß";
	if (head != 11 || mixed.length != 12 || mixed.charCodeAt(11) != 0xDF || mixed.substring(10) != "dß")
		return 7;
	var parts = "ab,é🙂,c".split(",");
	if (parts.length != 3 || parts[0].length != 2 || parts[1].length != 3 || parts[1].charCodeAt(1) != 0xD83D
		|| parts[2].charAt(0) != "c")
		return 8;
	var astral = "x🙂y".substring(1, 3);
	if (astral.length != 2 || (astral + "z").length != 3 || (astral + "z").charAt(2) != "z")
		return 9;
	return 42;
}
