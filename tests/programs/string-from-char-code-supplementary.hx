import std.bytes.Bytes;

// String.fromCharCode and StringBuilder.appendChar: a code point above U+FFFF is one four-byte sequence, a lone surrogate or a
// code past U+10FFFF throws "Invalid unicode char N".
function main():Int {
	var emoji = String.fromCharCode(0x1F600);
	if (emoji.byteLength() != 4 || emoji.codePointCount() != 1 || emoji.codePointAt(emoji.startIndex()) != 0x1F600)
		return 1;
	if (emoji != "\u{1F600}" || Bytes.ofString(emoji).toHex() != "f09f9880")
		return 2;
	if (String.fromCharCode(0x10000) != "\u{10000}" || String.fromCharCode(0x10FFFF) != "\u{10FFFF}")
		return 3;
	if (String.fromCharCode(0xE9) != "é" || String.fromCharCode(0xFFFF).byteLength() != 3)
		return 4;
	var buffer = new std.text.StringBuilder();
	buffer.appendChar("a".code);
	buffer.appendChar(0x1F600);
	buffer.appendChar(0x2026);
	buffer.appendChar(0x10FFFF);
	if (buffer.toString().byteLength() != 12)
		return 5;
	var text = buffer.toString();
	if (text != "a\u{1F600}…\u{10FFFF}" || Bytes.ofString(text).toHex() != "61f09f9880e280a6f48fbfbf")
		return 6;
	for (code in [0xD800, 0xDFFF, 0x110000]) {
		if (invalid(() -> String.fromCharCode(code)) != 'Invalid unicode char $code')
			return 7;
		if (invalid(() -> new std.text.StringBuilder().appendChar(code)) != 'Invalid unicode char $code')
			return 8;
	}
	return 42;
}

function invalid(action:() -> Void):String {
	try {
		action();
	} catch (error:Exception) {
		return error.message;
	}
	return "no error";
}
