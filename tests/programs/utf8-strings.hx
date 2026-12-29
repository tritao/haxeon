import haxe.io.Bytes;

// ADR 0012 Step 4: UTF-8 string storage with UTF-16 integer API parity across 1B/2B/3B/4B code points.
function main():Int {
	var ascii = "hello";
	var latin = "café";
	var cjk = "中€";
	var emoji = "😀";
	var mixed = "aé中😀z";

	// UTF-16 lengths and UTF-8 byte lengths.
	if (ascii.length != 5 || latin.length != 4 || cjk.length != 2 || emoji.length != 2 || mixed.length != 6)
		return 1;
	if (Bytes.ofString(ascii).length != 5 || Bytes.ofString(latin).length != 5 || Bytes.ofString(cjk).length != 6
		|| Bytes.ofString(emoji).length != 4 || Bytes.ofString(mixed).length != 11)
		return 2;

	// charCodeAt: ASCII fast path + non-ASCII BMP + astral surrogate pair + out-of-bounds.
	if (ascii.charCodeAt(0) != 104 || ascii.charCodeAt(4) != 111 || ascii.charCodeAt(-1) != -1
		|| ascii.charCodeAt(5) != -1)
		return 3;
	if (mixed.charCodeAt(0) != 97 || mixed.charCodeAt(1) != 0xE9 || mixed.charCodeAt(2) != 0x4E2D
		|| mixed.charCodeAt(3) != 0xD83D || mixed.charCodeAt(4) != 0xDE00 || mixed.charCodeAt(5) != 122
		|| mixed.charCodeAt(6) != -1)
		return 4;

	// charAt + substring (whole code points, reversed, clamped, and mid-surrogate).
	if (mixed.charAt(1) != "é" || mixed.charAt(2) != "中" || mixed.charAt(5) != "z" || mixed.charAt(6) != "")
		return 5;
	if (mixed.charAt(3).charCodeAt(0) != 0xD83D || mixed.charAt(4).charCodeAt(0) != 0xDE00)
		return 6;
	if (mixed.substring(1, 5) != "é中😀" || mixed.substring(5, 1) != "é中😀" || mixed.substring(-2, 2) != "aé")
		return 7;
	if (emoji.substring(0, 1).charCodeAt(0) != 0xD83D || emoji.substring(1, 2).charCodeAt(0) != 0xDE00)
		return 8;

	// indexOf / lastIndexOf across astral characters.
	if (mixed.indexOf("中") != 2 || mixed.indexOf("😀") != 3 || mixed.indexOf("z") != 5 || mixed.indexOf("z", 4) != 5
		|| mixed.indexOf("é", 2) != -1 || mixed.indexOf("", 3) != 3)
		return 9;
	var repeated = "é😀é😀é";
	if (repeated.lastIndexOf("é") != 6 || repeated.lastIndexOf("é", 5) != 3 || repeated.lastIndexOf("😀") != 4
		|| repeated.lastIndexOf("😀", 3) != 1)
		return 10;

	// String.fromCharCode + StringBuilder (append, appendChar).
	if (String.fromCharCode(0xE9) != "é" || String.fromCharCode(0x4E2D) != "中" || String.fromCharCode(0x1F600) != "😀")
		return 11;
	var buf = new std.text.StringBuilder();
	buf.append("a");
	buf.appendChar(0xE9);
	buf.appendChar(0x4E2D);
	buf.appendChar(0x1F600);
	buf.append(mixed.substr(5, 1));
	if (buf.toString().length != 6 || buf.toString() != mixed)
		return 12;

	// split, replace, startsWith, endsWith, trim, case mapping.
	if (mixed.split("中").join("|") != "aé|😀z" || "é中".split("").join(",") != "é,中")
		return 13;
	if (StringTools.replace(repeated, "😀", "-") != "é-é-é")
		return 14;
	if (!StringTools.startsWith(mixed, "aé") || !StringTools.endsWith(mixed, "😀z")
		|| StringTools.trim("  é😀 \t\n") != "é😀")
		return 15;
	if ("AbCÉ中😀".toLowerCase() != "abcé中😀" || "AbCé中😀".toUpperCase() != "ABCÉ中😀")
		return 16;
	if (!StringTools.isSpace(" é😀 ", 0) || StringTools.isSpace(" é😀 ", 1) || !StringTools.isSpace(" é😀 ", 4))
		return 17;

	// Map<String, Int> hashing agreement between literal and runtime-built non-ASCII keys.
	var map:Map<String, Int> = new Map();
	map.set(mixed, 100);
	map.set("😀", 200);
	var built = "a" + "é" + "中" + String.fromCharCode(0x1F600) + "z";
	if (map.get(built) != 100 || map.get(String.fromCharCode(0x1F600)) != 200)
		return 18;

	// Code-point ordering & Reflect.compare & Std.string.
	if (!("a" < "é" && "é" < "中" && "中" < "😀") || Reflect.compare("中", "😀") >= 0
		|| Reflect.compare(mixed, built) != 0)
		return 19;
	if (Std.string({label: "é😀"}).indexOf("é😀") < 0)
		return 20;

	// TextIndex / utf8Bytes round-trip.
	var idx = mixed.find("😀");
	if (idx == null || mixed.codePointAt(idx) != 0x1F600 || mixed.slice(idx, mixed.endIndex()) != "😀z")
		return 21;
	var view = mixed.utf8Bytes();
	if (view.length != 11 || view.get(0) != 97 || view.get(10) != 122)
		return 22;

	return 42;
}
