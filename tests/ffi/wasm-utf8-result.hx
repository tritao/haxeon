import Utf8Result;
import runtime.ValueText;
import std.bytes.Bytes;

function main():Int {
	var text = Utf8Result.text();
	if (text.byteLength() != 6 || text.utf8Bytes().codePointAt(0) != 233 || text.utf8Bytes().drop(2) != "🙂")
		return 1;
	var optional = Utf8Result.optional(1);
	if (optional == null || optional != text || Utf8Result.optional(0) != null)
		return 2;
	Utf8Result.overwrite();
	if (text != "é🙂" || optional != "é🙂" || Bytes.ofString(text).length != 6)
		return 3;
	// Strings made at run time reach C terminated at every length, the ones that fill their block included.
	var made = "";
	for (length in 1...64) {
		made += "a";
		var sliced = ("é" + made).utf8Bytes().drop(2);
		var number = ValueText.of(length * 1000003);
		if (Utf8Result.byteLength(made) != length)
			return 4;
		if (Utf8Result.byteLength(sliced) != length)
			return 5;
		if (Utf8Result.byteLength(number) != number.byteLength())
			return 6;
	}
	return 42;
}
