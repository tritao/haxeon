// A String's UTF-16 length gives the answers a scan would, ASCII or not, wherever a target keeps it: Wasm counts it on each
// call, and HashLink and the C backend keep a long String's count per thread (`hx_string_length`), which must not answer for
// another String, also after the collector has reused the first one's memory.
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
	for (round in 0...2000) {
		// Past 64 bytes, and more strings at once than a thread remembers.
		var fill = StringTools.lpad("", "a", 70 + round % 5);
		var long = [fill, fill + "é", fill + "🙂", fill + "éé", fill + "ab", "ß" + fill];
		var extra = [0, 1, 2, 2, 2, 1];
		for (pass in 0...2)
			for (at in 0...long.length)
				if (long[at].length != fill.length + extra[at])
					return 10;
		if (round % 100 == 0)
			std.memory.Collector.collect();
		if (long[2].charCodeAt(fill.length + 1) != 0xDE42 || long[5].charAt(fill.length) != "a")
			return 11;
	}
	return 42;
}
