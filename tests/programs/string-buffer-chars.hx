function main():Int {
	var buf = new std.text.StringBuilder();
	if (buf.byteLength() != 0 || buf.toString() != "")
		return 1;
	buf.append("abc");
	buf.append("12");
	buf.append("1.5");
	buf.append("true");
	if (buf.toString() != "abc121.5true" || buf.byteLength() != 12)
		return 2;
	buf.appendChar(65);
	buf.appendChar(66);
	buf.append("hello".utf8Bytes().slice(1, 4));
	buf.append("world".utf8Bytes().drop(2));
	var expected = "abc121.5trueABellrld";
	if (buf.toString() != expected || buf.byteLength() != expected.byteLength())
		return 3;

	// toString is a snapshot: the buffer keeps accepting pieces afterwards.
	var first = buf.toString();
	buf.append("!");
	if (first != expected || buf.toString() != expected + "!")
		return 4;

	// Growth across many reallocations.
	var big = new std.text.StringBuilder();
	for (i in 0...100000)
		big.append("xy");
	var joined = big.toString();
	if (big.byteLength() != 200000 || joined.byteLength() != 200000 || joined.utf8Bytes().drop(199999) != "y"
		|| joined.utf8Bytes().take(1) != "x")
		return 5;

	// One-byte slices: in range, at the end, and repeated.
	var text = "hello", bytes = text.utf8Bytes();
	if (bytes.slice(1, 2) != "e" || bytes.slice(4, 5) != "o" || bytes.slice(5, 5) != ""
		|| bytes.slice(0, 1) + bytes.slice(0, 1) != "hh")
		return 6;

	// Characters from fromCharCode and slices are ordinary strings: they compare, concatenate and index normally.
	var a = String.fromCharCode(97);
	if (a != "a" || a + a != "aa" || (a + "b").utf8Bytes().drop(1) != "b")
		return 7;
	var line = new std.text.StringBuilder();
	for (i in 0...60)
		line.append("ACGT".utf8Bytes().slice(i % 4, i % 4 + 1));
	if (line.byteLength() != 60 || line.toString().utf8Bytes().drop(59) != "T")
		return 8;

	// Appending parts of a string, empty ones included.
	var sub = new std.text.StringBuilder(), source = "abcdef".utf8Bytes();
	sub.append(source.drop(4));
	sub.append(source.slice(3, 5));
	sub.append(source.take(2));
	sub.append(source.slice(1, 1));
	sub.append(source.drop(10));
	sub.append(source.drop(4));
	sub.append("".utf8Bytes().take(5));
	if (sub.toString() != "efdeabef")
		return 9;

	// String.replace exercises StringBuilder.appendSub across segments.
	if ("a-bb-ccc-bb".replace("bb", "X") != "a-X-ccc-X" || "hello".replace("z", "y") != "hello")
		return 10;
	return 42;
}
