import haxe.io.Bytes;
import std.text.Utf16;

// ADR 0012: UTF-8 string storage, its byte and UTF-16 counts, and byte positions across 1B/2B/3B/4B code points.
function main():Int {
	var ascii = "hello";
	var latin = "café";
	var cjk = "中€";
	var emoji = "😀";
	var mixed = "aé中😀z";

	// Code points, UTF-16 units and UTF-8 byte lengths.
	if (ascii.byteLength() != 5 || latin.byteLength() != 5 || cjk.byteLength() != 6 || emoji.byteLength() != 4
		|| mixed.byteLength() != 11)
		return 1;
	if (Utf16.unitCount(ascii) != 5 || Utf16.unitCount(latin) != 4 || Utf16.unitCount(cjk) != 2
		|| Utf16.unitCount(emoji) != 2 || Utf16.unitCount(mixed) != 6 || mixed.codePointCount() != 5
		|| Bytes.ofString(mixed).length != 11)
		return 2;

	// Bytes, UTF-16 units and compat's fastCodeAt, in and out of bounds.
	if (ascii.utf8Bytes().get(0) != 104 || ascii.utf8Bytes().get(4) != 111
		|| StringTools.fastCodeAt(ascii, -1) != -1 || StringTools.fastCodeAt(ascii, 5) != -1
		|| StringTools.fastCodeAt(mixed, 1) != 0xC3)
		return 3;
	var units = [for (unit in mixed.utf16Units()) unit];
	if (units.join(",") != "97,233,20013,55357,56832,122")
		return 4;

	// Slices between code points.
	if (mixed.utf8Bytes().slice(1, 10) != "é中😀" || mixed.utf8Bytes().take(3) != "aé"
		|| mixed.utf8Bytes().drop(10) != "z" || mixed.utf8Bytes().drop(99) != "")
		return 5;

	// Searching across astral characters, in bytes.
	if (mixed.utf8Bytes().indexOf("中") != 3 || mixed.utf8Bytes().indexOf("😀") != 6
		|| mixed.utf8Bytes().indexOf("z", 4) != 10 || mixed.utf8Bytes().indexOf("é", 3) != -1
		|| mixed.utf8Bytes().indexOf("", 3) != 3)
		return 9;
	var repeated = "é😀é😀é";
	if (repeated.utf8Bytes().lastIndexOf("é") != 12 || repeated.utf8Bytes().lastIndexOf("😀") != 8)
		return 10;

	// String.fromCharCode + StringBuilder (append, appendChar).
	if (String.fromCharCode(0xE9) != "é" || String.fromCharCode(0x4E2D) != "中" || String.fromCharCode(0x1F600) != "😀")
		return 11;
	var buf = new std.text.StringBuilder();
	buf.append("a");
	buf.appendChar(0xE9);
	buf.appendChar(0x4E2D);
	buf.appendChar(0x1F600);
	buf.append(mixed.utf8Bytes().drop(10));
	if (buf.toString().byteLength() != 11 || buf.toString() != mixed)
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
	if (!StringTools.isSpace(" é😀 ", 0) || StringTools.isSpace(" é😀 ", 1) || !StringTools.isSpace(" é😀 ", 7))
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
	if (!Std.string({label: "é😀"}).contains("é😀"))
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
