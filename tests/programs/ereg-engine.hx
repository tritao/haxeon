// EReg on std.regex, on every target: the syntax it refuses at construction (backreferences and lookaround among it),
// non-ASCII subjects with positions in UTF-16 units, loops whose body can match nothing, and `$` at the end only.
function refuses(pattern:String):Bool {
	try {
		new EReg(pattern, "");
		return false;
	} catch (error:Exception) {
		return StringTools.startsWith(error.message, "Invalid regular expression");
	}
}

function main():Int {
	var refused = [
		"(",
		"a)",
		"[a-",
		"(a)\\1",
		"(?<=a)b",
		"(?=.)",
		"^a(?!b)",
		"a++",
		"*a",
		"[[:alpha:]]",
		"[z-a]",
		"a{3,2}"
	];
	for (pattern in refused)
		if (!refuses(pattern))
			return 1;
	var badOption = false;
	try
		new EReg("a", "x")
	catch (error:Exception)
		badOption = true;
	if (!badOption)
		return 2;
	var named = ~/(?<year>\d{4})-(\d\d)/;
	if (!named.match("in 2026-12") || named.matched(1) != "2026" || named.matched(2) != "12")
		return 3;
	var empty = ~/(a*)*b/;
	if (!empty.match("aaab") || empty.matched(0) != "aaab" || empty.match("aaaa"))
		return 4;
	// `.` and classes take whole code points; positions stay UTF-16 offsets like String.
	var accented = ~/^caf.$/;
	if (!accented.match("café") || !~/[é]/.match("é") || ~/^[^é]$/.match("é"))
		return 5;
	var word = ~/é+/;
	if (!word.match("xééy") || word.matched(0) != "éé" || word.matchedPos().pos != 1)
		return 6;
	if (~/x*/g.replace("ée", "-") != "-é-e-")
		return 7;
	var emoji = ~/🙂+/;
	if (!~/^.$/.match("🙂") || !emoji.match("a🙂🙂b") || emoji.matchedPos().pos != 1 || emoji.matchedPos().len != 4
		|| emoji.matched(0) != "🙂🙂"
		|| ~/x*/g.replace("🙂e", "-") != "-🙂-e-")
		return 8;
	var long = new std.text.StringBuilder();
	for (index in 0...20000)
		long.append("ab");
	if (!~/^(ab)+$/.match(long.toString()) || !~/^.*$/.match(long.toString()))
		return 8;
	// `$` is the end of the text, as in JavaScript and RE2: a final line feed is not passed over, except by `m`.
	if (!~/end$/.match("the end") || ~/end$/.match("the end\n") || !~/end$/m.match("the end\n"))
		return 9;
	// A part of a text ends, for `$`, where the part does; `^` stays the start of the whole text.
	var part = ~/b+$/;
	if (!part.matchSub("abbc", 1, 2) || part.matchedPos().pos != 1 || part.matchSub("abbc", 1)
		|| ~/^b/.matchSub("abbc", 1))
		return 10;
	return 42;
}
