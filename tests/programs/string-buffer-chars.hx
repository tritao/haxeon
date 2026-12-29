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
	buf.append("hello".substr(1, 3));
	buf.append("world".substr(2));
	var expected = "abc121.5trueABellrld";
	if (buf.toString() != expected || buf.byteLength() != expected.length)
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
	if (big.byteLength() != 200000 || joined.length != 200000 || joined.charAt(199999) != "y"
		|| joined.charAt(0) != "x")
		return 5;

	// charAt: in range, out of range, and repeated.
	var text = "hello";
	if (text.charAt(1) != "e" || text.charAt(4) != "o" || text.charAt(5) != "" || text.charAt(-1) != ""
		|| text.charAt(0) + text.charAt(0) != "hh")
		return 6;

	// Characters from fromCharCode and charAt are ordinary strings: they compare, concatenate and index normally.
	var a = String.fromCharCode(97);
	if (a != "a" || a + a != "aa" || (a + "b").charAt(1) != "b")
		return 7;
	var line = new std.text.StringBuilder();
	for (i in 0...60)
		line.append("ACGT".charAt(i % 4));
	if (line.toString().length != 60 || line.toString().charAt(59) != "T")
		return 8;

	// addSub edge cases: negative pos, negative/zero/oversized len, out-of-bounds pos, empty source.
	var sub = new std.text.StringBuilder();
	sub.append("abcdef".substr(-2));
	sub.append("abcdef".substr(-3, 2));
	sub.append("abcdef".substr(-100, 2));
	sub.append("abcdef".substr(1, 0));
	sub.append("abcdef".substr(1, -5));
	sub.append("abcdef".substr(10, 2));
	sub.append("abcdef".substr(4, 100));
	sub.append("".substr(0, 5));
	if (sub.toString() != "efdeabef")
		return 9;

	// String.replace exercises StringBuilder.appendSub across segments.
	if ("a-bb-ccc-bb".replace("bb", "X") != "a-X-ccc-X" || "hello".replace("z", "y") != "hello")
		return 10;
	return 42;
}
