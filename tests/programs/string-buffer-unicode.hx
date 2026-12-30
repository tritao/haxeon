function main():Int {
	// Characters beyond ASCII go through the shared one-character cache (below 256) or a fresh string (above it).
	var buf = new std.text.StringBuilder();
	buf.appendChar(65);
	buf.appendChar(0xE9);
	buf.appendChar(0x263A);
	buf.append("h\u00E9llo".utf8Bytes().slice(1, 4));
	var expected = "A\u00E9\u263A\u00E9l";
	if (buf.toString() != expected || buf.byteLength() != expected.byteLength() || buf.toString().codePointCount() != 5)
		return 1;
	var text = "h\u00E9llo\u263A", bytes = text.utf8Bytes();
	if (bytes.slice(1, 3) != "\u00E9" || bytes.drop(6) != "\u263A" || bytes.drop(9) != "")
		return 2;
	if (String.fromCharCode(0x263A) != "\u263A" || String.fromCharCode(0xE9) != "\u00E9"
		|| bytes.codePointAt(6) != 0x263A)
		return 3;
	return 42;
}
