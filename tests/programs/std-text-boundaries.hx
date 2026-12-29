import std.text.TextIndex;
import std.text.Utf16;
import std.text.Utf8Bytes;

// ADR 0012: the byte operations of `Utf8Bytes`, which a `@:noGc` scanner can use, and the UTF-16 conversions of `Utf16`,
// for the protocols that count in units, with non-ASCII and astral text.
@:noGc function scan(bytes:Utf8Bytes):Int {
	var found = 0;
	for (offset in 0...bytes.length)
		if (bytes.isBoundary(offset) && (bytes.startsAt(offset, "é") || bytes.get(offset) == "z".code))
			found++;
	return found + bytes.indexOf("😀") + bytes.lastIndexOf("é") + (bytes.textIndex(0).equals(bytes.textIndex(0))
		? 0 : 100);
}

function main():Int {
	// Bytes: a at 0, é at 1, 中 at 3, 😀 at 6, é at 10, z at 12.
	var text = "aé中😀éz", bytes = text.utf8Bytes();
	if (bytes.text != text || bytes.length != 13 || scan(bytes) != 3 + 6 + 10)
		return 1;
	if (!bytes.isBoundary(0) || !bytes.isBoundary(13) || bytes.isBoundary(2) || bytes.isBoundary(-1)
		|| bytes.isBoundary(14))
		return 2;
	if (!bytes.startsAt(6, "😀é") || bytes.startsAt(12, "zz") || bytes.startsAt(-1, "a") || !bytes.startsAt(13, "")
		|| bytes.startsAt(14, ""))
		return 3;
	if (bytes.indexOf("é") != 1 || bytes.indexOf("é", 2) != 10 || bytes.indexOf("é", 99) != -1
		|| bytes.indexOf("q") != -1
		|| bytes.lastIndexOf("a") != 0 || bytes.lastIndexOf("q") != -1)
		return 4;
	if (bytes.slice(1, 6) != "é中" || bytes.slice(0, 13) != text || bytes.slice(13, 13) != "")
		return 5;
	if (bytes.take(0) != "" || bytes.take(3) != "aé" || bytes.take(99) != text || bytes.drop(0) != text
		|| bytes.drop(10) != "éz" || bytes.drop(13) != "" || bytes.drop(99) != "")
		return 6;
	if (!throws(() -> bytes.slice(2, 3)) || !throws(() -> bytes.slice(1, 2)) || !throws(() -> bytes.slice(3, 1))
		|| !throws(() -> bytes.slice(0, 14)) || !throws(() -> bytes.take(2)) || !throws(() -> bytes.take(-1))
		|| !throws(() -> bytes.drop(7)) || !throws(() -> bytes.drop(-1)) || !throws(() -> bytes.get(-1))
		|| !throws(() -> bytes.get(13)) || !throws(() -> bytes.textIndex(2)) || !throws(() -> bytes.textIndex(14)))
		return 7;
	if ("".utf8Bytes().length != 0 || "".utf8Bytes().take(0) != "" || !throws(() -> "".utf8Bytes().get(0)))
		return 8;

	// Units: a 1, é 1, 中 1, 😀 2, é 1, z 1.
	if (Utf16.unitCount(text) != 7 || Utf16.unitCount("") != 0 || Utf16.unitCount("abc") != 3
		|| Utf16.unitCount("😀😀") != 4)
		return 9;
	var units = [0, 1, 2, 3, 5, 6, 7], offsets = [0, 1, 3, 6, 10, 12, 13];
	var previousUnits = 0, previous = text.startIndex();
	for (at in 0...units.length) {
		var index = bytes.textIndex(offsets[at]);
		if (!Utf16.indexAtUnit(text, units[at]).equals(index) || Utf16.unitsAt(text, index) != units[at])
			return 10;
		// Counting on from the last pair answers the same.
		if (!Utf16.indexAtUnit(text, units[at], previousUnits, previous).equals(index)
			|| Utf16.unitsAt(text, index, previousUnits, previous) != units[at])
			return 11;
		previousUnits = units[at];
		previous = index;
	}
	// Between the surrogates of 😀, and past the end.
	if (!Utf16.indexAtUnit(text, 4).equals(bytes.textIndex(10)) || !Utf16.indexAtUnit(text, 99).equals(text.endIndex())
		|| !Utf16.indexAtUnit("abc", 2).equals("abc".utf8Bytes().textIndex(2)))
		return 12;
	var six = bytes.textIndex(6), longer = "0123456789012345", far:TextIndex = longer.endIndex();
	if (!throws(() -> Utf16.indexAtUnit(text, -1)) || !throws(() -> Utf16.indexAtUnit(text, 1, 3, six))
		|| !throws(() -> Utf16.indexAtUnit(text, 5, 3, null)) || !throws(() -> Utf16.indexAtUnit(text, 5, null, six))
		|| !throws(() -> Utf16.unitsAt(text, text.startIndex(), 3, six)) || !throws(() -> Utf16.unitsAt(text, far))
		|| !throws(() -> Utf16.unitsAt("é", "ab".indexAfter("ab".startIndex()))))
		return 13;
	return 42;
}

function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}
