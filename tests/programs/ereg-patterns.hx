import std.text.Utf16;

// EReg over the pattern forms applications use, on std.regex everywhere; the parity suite holds the targets to the same
// answers.
function anchoredClasses():Int {
	var hash = ~/^[0-9a-f]{64}$/;
	var digest = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
	if (!hash.match(digest) || hash.match(digest + "0") || hash.match(digest.utf8Bytes().drop(1))
		|| hash.match("Z" + digest.utf8Bytes().drop(1)))
		return 1;
	var ifc = ~/^Ifc[A-Za-z0-9]+$/;
	if (!ifc.match("IfcWallStandardCase") || ifc.match("IfcWall_Case") || ifc.match("Ifc") || ifc.match("xIfcWall"))
		return 1;
	var guid = ~/^[0-3][0-9A-Za-z_$]{21}$/;
	if (!guid.match("2O2Fr$t4X7Zf8NOew3FLOH") || guid.match("4O2Fr$t4X7Zf8NOew3FLOH")
		|| guid.match("2O2Fr$t4X7Zf8NOew3FLO"))
		return 1;
	var drive = ~/^[A-Za-z]:/;
	if (!drive.match("C:\\models") || drive.match("/home/c:") || drive.match("1:"))
		return 1;
	var negated = ~/[^a-z ]+/;
	if (!negated.match("some words 42 here") || negated.matched(0) != "42")
		return 1;
	return 0;
}

function captures():Int {
	var stamp = ~/^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})$/;
	if (!stamp.match("2026-09-30T14:05:59") || stamp.matched(1) != "2026" || stamp.matched(2) != "09"
		|| stamp.matched(3) != "30"
		|| stamp.matched(4) != "14" || stamp.matched(5) != "05" || stamp.matched(6) != "59")
		return 2;
	if (stamp.match("2026-09-30T14:05:5") || stamp.match("2026-9-30T14:05:59"))
		return 2;
	var optional = ~/(a)|(b)/;
	if (!optional.match("xb") || optional.matched(2) != "b" || optional.matchedPos().pos != 1
		|| optional.matchedLeft() != "x")
		return 2;
	var nonCapturing = ~/(?:ab)+(c)/;
	if (!nonCapturing.match("zababcd") || nonCapturing.matched(0) != "ababc" || nonCapturing.matched(1) != "c"
		|| nonCapturing.matchedRight() != "d")
		return 2;
	var position = nonCapturing.matchedPos();
	return position.pos == 1 && position.len == 5 ? 0 : 2;
}

function quantifiers():Int {
	var greedy = ~/<.+>/, lazy = ~/<.+?>/;
	if (!greedy.match("<a><b>") || greedy.matched(0) != "<a><b>" || !lazy.match("<a><b>") || lazy.matched(0) != "<a>")
		return 4;
	var counted = ~/^x{2,3}y{2,}z?$/;
	if (!counted.match("xxyy")
		|| !counted.match("xxxyyyyz")
		|| counted.match("xyy")
		|| counted.match("xxxxyy")
		|| counted.match("xxy"))
		return 4;
	var shorthand = ~/\w+\s*=\s*\S+/;
	if (!shorthand.match("  name =  value;") || shorthand.matched(0) != "name =  value;")
		return 4;
	var alternatives = ~/^(cat|category|dog)s?$/;
	if (!alternatives.match("categorys")
		|| alternatives.matched(1) != "category"
		|| !alternatives.match("dogs")
		|| alternatives.match("cow"))
		return 4;
	var literalBrace = ~/a{,2}/;
	if (!literalBrace.match("xa{,2}") || literalBrace.matched(0) != "a{,2}")
		return 4;
	var escapes = ~/\$\d+\.\d{2}/;
	return escapes.match("cost: $12.50!") && escapes.matched(0) == "$12.50" ? 0 : 4;
}

function flags():Int {
	var insensitive = ~/^ifc[a-z]+$/i;
	if (!insensitive.match("IFCWALL") || !insensitive.match("IfcSlab") || insensitive.match("IFC_WALL"))
		return 8;
	var global = ~/\s+/g;
	if (global.replace("a  b \t c", " ") != "a b c")
		return 8;
	var parts = global.split("one two  three");
	if (parts.length != 3 || parts[0] != "one" || parts[2] != "three")
		return 8;
	var single = ~/,/;
	if (single.replace("a,b,c", ";") != "a;b,c" || single.split("a,b,c").length != 2)
		return 8;
	var swap = ~/(\w+)@(\w+)/g;
	if (swap.replace("x@y and p@q", "$2 at $1") != "y at x and q at p")
		return 8;
	var lines = ~/^\w+$/m;
	if (!lines.match("first line\nsecond\nthird line") || lines.matched(0) != "second")
		return 8;
	var mapped = ~/\d+/g.map("a1b22c333", expression -> "<" + expression.matched(0).byteLength() + ">");
	return mapped == "a<1>b<2>c<3>" ? 0 : 8;
}

/** The words of `text` from `position` on, each with its position as `matchedPos` gives it, asked for twice. */
function positions(expression:EReg, text:String, position:Int):String {
	var found:Array<String> = [];
	while (expression.matchSub(text, position)) {
		var at = expression.matchedPos();
		if (text.slice(Utf16.indexAtUnit(text, at.pos),
			Utf16.indexAtUnit(text, at.pos + at.len)) != expression.matched(0)
			|| expression.matchedPos().pos != at.pos)
			return "wrong position";
		found.push(expression.matched(0) + at.pos);
		position = at.pos + at.len;
	}
	return found.join(" ");
}

/** Positions count UTF-16 units, going on in a text, back in it, and to another one, whatever the last match was. */
function textPositions():Int {
	var word = ~/[a-z]+/, mixed = "ab é cd 😀 ef\u20ACgh", plain = "ab e cd xx ef-gh";
	if (positions(word, mixed, 0) != "ab0 cd5 ef11 gh14" || positions(word, plain, 0) != "ab0 e3 cd5 xx8 ef11 gh14")
		return 16;
	if (!word.matchSub(mixed, 12) || word.matchedPos().pos != 12 || !word.matchSub(mixed, 3)
		|| word.matchedPos().pos != 5)
		return 16;
	// Another text of the same length, then a part that ends inside a word.
	if (!word.matchSub("é" + mixed.utf8Bytes().drop(1), 4) || word.matchedPos().pos != 5 || !word.matchSub(mixed, 10, 2)
		|| word.matched(0) != "e" || word.matchedPos().pos != 11 || word.matchedPos().len != 1)
		return 16;
	if (word.matchSub(mixed, 16) || !word.match(mixed) || word.matchedPos().pos != 0)
		return 16;
	var mapped = ~/[a-z]+/g.map(mixed, expression -> Std.string(expression.matchedPos().pos));
	if (mapped != "0 é 5 😀 11\u20AC14")
		return 16;
	word.matchSub(mixed, 11);
	return word.replace(mixed, "-") == "- é cd 😀 ef\u20ACgh" && word.matchedPos().pos == 0 ? 0 : 16;
}

function main():Int {
	var failures = anchoredClasses() | captures() | quantifiers() | flags() | textPositions();
	return failures == 0 ? 42 : failures;
}
