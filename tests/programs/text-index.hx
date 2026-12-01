// Positions in text as std.text.TextIndex (ADR 0012): stepping by code point, searching, slicing, sizes and the views,
// on text with characters of one, two, three and four UTF-8 bytes, so a target counting the wrong unit is caught.

function throws(action:Void->Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

function main():Int {
	var text = "aé€😀b";
	if (text.byteLength() != 1 + 2 + 3 + 4 + 1 || text.codePointCount() != 5 || "".byteLength() != 0)
		return 1;
	var codes = [for (code in text.codePoints()) code];
	if (codes.join(",") != "97,233,8364,128512,98")
		return 2;
	var start = text.startIndex(), end = text.endIndex();
	if (!start.isBefore(end) || end.isBefore(start) || !"".startIndex().equals("".endIndex()))
		return 3;
	var steps = 0, index = start;
	while (!index.equals(end)) {
		index = text.indexAfter(index);
		steps++;
	}
	if (steps != 5 || !text.indexBefore(text.indexAfter(start)).equals(start))
		return 4;
	var emoji = text.find("😀");
	if (emoji == null || text.codePointAt(emoji) != 0x1F600 || text.slice(emoji) != "😀b")
		return 5;
	if (text.slice(start, emoji) != "aé€" || text.slice(text.indexAfter(emoji)) != "b"
		|| text.codePointAt(text.indexBefore(end)) != "b".code || text.codePointAt(text.indexBefore(emoji)) != 8364)
		return 6;
	if (text.find("x") != null || text.find("a", text.indexAfter(start)) != null)
		return 7;
	var repeated = "ab€ab€";
	var last = repeated.findLast("ab");
	var first = repeated.find("ab");
	if (last == null || first == null || !first.isBefore(last) || repeated.slice(last) != "ab€")
		return 8;
	var earlier = repeated.findLast("ab", last);
	if (earlier == null || !earlier.equals(first) || repeated.findLast("€", first) != null)
		return 9;
	var indices = [for (at in text.indices()) text.codePointAt(at)];
	if (indices.join(",") != codes.join(","))
		return 10;
	if (!throws(() -> text.indexAfter(end)) || !throws(() -> text.indexBefore(start))
		|| !throws(() -> text.codePointAt(end))
		|| !throws(() -> text.slice(emoji, start)))
		return 11;
	// An index taken from a longer text is outside a shorter one.
	if (!throws(() -> "a".slice(end)))
		return 12;
	return 42;
}
