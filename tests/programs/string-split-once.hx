// UTF-8 String ergonomics (std.builtin.StringMethods): removeSuffix, splitOnce and splitOnceLast across ASCII,
// multi-byte Latin/CJK/emoji, empty strings/delimiters, repeated delimiters, boundaries and full matches.

function samePair(pair:Null<{before:String, after:String}>, before:String, after:String):Bool
	return pair != null && pair.before == before && pair.after == after;

function main():Int {
	// removeSuffix: ASCII, UTF-8, empty, missing, longer, exact and repeated.
	if ("hello.hx".removeSuffix(".hx") != "hello" || "hello.hx".removeSuffix(".txt") != "hello.hx")
		return 1;
	if ("café".removeSuffix("é") != "caf" || "naïve.été".removeSuffix(".été") != "naïve")
		return 2;
	if ("東京駅".removeSuffix("駅") != "東京" || "ok😀".removeSuffix("😀") != "ok"
		|| "a😀b".removeSuffix("😀") != "a😀b")
		return 3;
	if ("".removeSuffix("") != "" || "abc".removeSuffix("") != "abc" || "".removeSuffix("a") != "")
		return 4;
	if ("abc".removeSuffix("abc") != "" || "é😀".removeSuffix("é😀") != "")
		return 5;
	if ("ab".removeSuffix("abc") != "ab" || "é".removeSuffix("aé") != "é"
		|| "foo.bar.bar".removeSuffix(".bar") != "foo.bar")
		return 6;

	// splitOnce: ASCII, repeated, multi-char, UTF-8, missing, empty and boundaries.
	if (!samePair("key=value".splitOnce("="), "key", "value") || !samePair("a:b:c".splitOnce(":"), "a", "b:c")
		|| !samePair("a::b::c".splitOnce("::"), "a", "b::c"))
		return 7;
	if (!samePair("café=naïve".splitOnce("="), "café", "naïve")
		|| !samePair("東京・大阪・京都".splitOnce("・"), "東京", "大阪・京都")
		|| !samePair("a😀b😀c".splitOnce("😀"), "a", "b😀c")
		|| !samePair("é😀—naïve—fin".splitOnce("—"), "é😀", "naïve—fin"))
		return 8;
	if ("abc".splitOnce(":") != null || "ab".splitOnce("abc") != null || "".splitOnce("a") != null)
		return 9;
	if (!samePair("abc".splitOnce(""), "", "abc") || !samePair("é😀".splitOnce(""), "", "é😀")
		|| !samePair("".splitOnce(""), "", ""))
		return 10;
	if (!samePair(":abc".splitOnce(":"), "", "abc") || !samePair("abc:".splitOnce(":"), "abc", "")
		|| !samePair("abc".splitOnce("abc"), "", "") || !samePair("😀".splitOnce("😀"), "", ""))
		return 11;

	// splitOnceLast: ASCII, paths/packages, overlapping multi-char, UTF-8, missing, empty and boundaries.
	if (!samePair("a:b:c".splitOnceLast(":"), "a:b", "c")
		|| !samePair("dir/sub/file.ext".splitOnceLast("/"), "dir/sub", "file.ext")
		|| !samePair("pkg.sub.Type".splitOnceLast("."), "pkg.sub", "Type")
		|| !samePair("a::b::c".splitOnceLast("::"), "a::b", "c")
		|| !samePair("a:::b".splitOnceLast("::"), "a:", "b"))
		return 12;
	if (!samePair("東京・大阪・京都".splitOnceLast("・"), "東京・大阪", "京都")
		|| !samePair("a😀b😀c".splitOnceLast("😀"), "a😀b", "c")
		|| !samePair("données/été/rapport.txt".splitOnceLast("/"), "données/été", "rapport.txt"))
		return 13;
	if ("abc".splitOnceLast(":") != null || "ab".splitOnceLast("abc") != null || "".splitOnceLast("a") != null)
		return 14;
	if (!samePair("abc".splitOnceLast(""), "abc", "") || !samePair("é😀".splitOnceLast(""), "é😀", "")
		|| !samePair("".splitOnceLast(""), "", ""))
		return 15;
	if (!samePair(":abc".splitOnceLast(":"), "", "abc") || !samePair("abc:".splitOnceLast(":"), "abc", "")
		|| !samePair("abc".splitOnceLast("abc"), "", "") || !samePair("😀".splitOnceLast("😀"), "", ""))
		return 16;

	// Bound method values and named arguments.
	var rm = "hello.hx".removeSuffix,
		first = "a:b:c".splitOnce,
		last = "a:b:c".splitOnceLast;
	if (rm(".hx") != "hello" || !samePair(first(":"), "a", "b:c") || !samePair(last(":"), "a:b", "c")
		|| !samePair("a=b".splitOnce(delimiter: "="), "a", "b"))
		return 17;

	return 42;
}
