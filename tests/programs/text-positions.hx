import std.bytes.Bytes;
import std.encoding.Base64;
import std.encoding.Url;
import std.fs.Path;
import std.text.Format;
import std.text.TextCursor;
import std.text.TextIndex;

// What ADR 0012 step 3 moved off integer positions answers the same on every target, with non-ASCII and astral text:
// prefixes, UTF-16 units, widths in code points, the cursor, paths, and the codecs' alphabets.
function main():Int {
	if ("--name=é".removePrefix("--") != "name=é" || "é-x".removePrefix("--") != "é-x" || "".removePrefix("") != "")
		return 1;
	var units = [for (unit in "a😀é".utf16Units()) unit];
	if (units.join(",") != '97,${0xD83D},${0xDE00},233')
		return 2;
	if (Bytes.ofString("😀", Utf16).toHex() != "3dd800de")
		return 3;
	// Widths count code points: "é" and "😀" are one each.
	if ("é".padStart(3, "0") != "00é" || "😀".padEnd(3, "é-") != "😀é-" || Format.center("😀", 3, "·") != "·😀·")
		return 4;
	if (Format.grouped(-1234567) != "-1,234,567" || Format.grouped(12) != "12" || Format.hex(-1) != "ffffffff"
		|| Format.hex(255, 4) != "00ff" || Format.hex(0) != "0")
		return 5;

	var cursor = new TextCursor("é😀=x");
	var start = cursor.index();
	cursor.skipWhile(code -> code != "=".code);
	if (cursor.sliceFrom(start) != "é😀" || cursor.peek() != "=".code || !cursor.skip("=".code)
		|| cursor.skip("=".code))
		return 6;
	if (!cursor.skipText("x") || !cursor.atEnd() || cursor.advance() != -1 || cursor.peek() != -1)
		return 7;
	var text = "a😀b", afterA = text.indexAfter(text.startIndex());
	if (new TextCursor(text, afterA).advance() != 0x1F600 || !throws(() -> new TextCursor(text).sliceFrom(afterA)))
		return 8;

	var path:Path = "/données/rapport.été.txt";
	if (path.name() != "rapport.été.txt" || path.extension() != "txt" || path.parent()?.toString() != "/données")
		return 9;
	var bare:Path = "é";
	if (bare.parent()?.toString() != "." || bare.extension() != "" || !(("/":Path).parent() == null))
		return 10;
	var hidden:Path = "/a/.é";
	if (hidden.extension() != "" || !path.isAbsolute() || bare.isAbsolute())
		return 11;

	if (Base64.encode(Bytes.ofString("é😀")) != "w6nwn5iA"
		|| Base64.encode(Bytes.ofString("\xFF\xFE"), UrlSafe) != "w7_Dvg==")
		return 12;
	if (Bytes.ofHex("C3A9").toString() != "é" || Bytes.ofString("é").toHex() != "c3a9"
		|| !throws(() -> Bytes.ofHex("é")))
		return 13;
	if (Url.encodeComponent("a é/😀") != "a%20%C3%A9%2F%F0%9F%98%80")
		return 14;
	// The UTF-8 view, and a byte offset back to the index of its code point.
	var bytes = "é😀a".utf8Bytes(), word = "é😀a";
	if (bytes.length != 7 || bytes.get(0) != 0xC3 || bytes.get(6) != "a".code
		|| !bytes.textIndex(2).equals(word.indexAfter(word.startIndex()))
		|| !bytes.textIndex(7).equals(word.endIndex()))
		return 15;
	if (!throws(() -> bytes.textIndex(1)) || !throws(() -> bytes.get(7)) || !throws(() -> bytes.textIndex(8)))
		return 16;
	if (!searches("aé😀aé😀") || !searches("") || !searches("aaaa") || !searches("x"))
		return 17;
	var found = "abcabc".utf8Bytes();
	if (found.indexOf("c", 3) != 5 || found.indexOf("c", 6) != -1 || found.indexOf("", 6) != 6
		|| found.indexOf("", 7) != -1
		|| found.indexOf("a", -4) != 0 || found.indexOf("abcabcd") != -1 || found.lastIndexOf("abc") != 3
		|| found.lastIndexOf("") != 6 || found.lastIndexOf("x") != -1 || !found.startsAt(3, "abc")
		|| found.startsAt(4, "abc") || found.startsAt(-1, "a") || !found.startsAt(6, ""))
		return 18;
	// Drive roots, under Windows rules whatever the host.
	if (!Path.ofSystem("C:/a", true).isAbsolute(true) || Path.ofSystem("C:a", true).isAbsolute(true)
		|| Path.ofSystem("é:/a", true).isAbsolute(true) || Path.ofSystem("C", true).isAbsolute(true)
		|| Path.ofSystem("c:./a", true).toString() != "c:a" || Path.ofSystem("C:\\", true).toString() != "C:/")
		return 19;
	return 42;
}

/** `find` and `findLast` answer as comparing at each code point does, for every part of `text` and some it has not. */
function searches(text:String):Bool {
	var needles = ["", "z", "é", "aé😀a", text + "a"];
	var positions = [for (index in text.indices()) index];
	positions.push(text.endIndex());
	for (from in 0...positions.length)
		for (to in from...positions.length)
			needles.push(text.slice(positions[from], positions[to]));
	for (needle in needles) {
		var first:Null<TextIndex> = null, last:Null<TextIndex> = null;
		for (at in positions)
			if (text.slice(at).startsWith(needle)) {
				if (first == null)
					first = at;
				last = at;
			}
		var found = text.find(needle), foundLast = text.findLast(needle);
		if ((found == null) != (first == null) || (foundLast == null) != (last == null))
			return false;
		if (found != null && first != null && !found.equals(first)
			|| foundLast != null && last != null && !foundLast.equals(last))
			return false;
		if (text.contains(needle) != (first != null))
			return false;
	}
	return true;
}

function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}
