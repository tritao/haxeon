// The JSON encoders' text against a plain one: every byte JSON escapes at every distance from a string's start, where the
// scan for them takes several bytes at once, beside characters of two to four bytes; integers and numbers at their limits;
// the commas and brackets of nested, empty and following containers; and what each encoder refuses.
import std.json.Json;
import std.json.JsonValue;
import std.text.StringBuilder;
import std.wire.JsonWire;

struct Leaf {
	public final name:String;
	public final empty:Array<Int>;
}

struct Tree {
	public final leaves:Array<Leaf>;
	public final grid:Array<Array<Int>>;
	public final byName:Map<String, Leaf>;
	public final byNumber:Map<Int, Bool>;
	public final none:Null<Leaf>;
	public final last:Int64;
}

/** `text` as a JSON string, a code point at a time. */
function quoted(text:String, digits:String):String {
	var output = new StringBuilder();
	output.append('"');
	for (code in text.codePoints())
		switch code {
			case 34: output.append('\\"');
			case 92: output.append("\\\\");
			case 8: output.append("\\b");
			case 9: output.append("\\t");
			case 10: output.append("\\n");
			case 12: output.append("\\f");
			case 13: output.append("\\r");
			case _ if (code < 32):
				output.append("\\u00");
				output.append(code < 16 ? "0" : "1");
				output.append(digits.utf8Bytes().slice(code & 15, (code & 15) + 1));
			case _: output.appendChar(code);
		}
	output.append('"');
	return output.toString();
}

function check(text:String):Bool {
	final lower = quoted(text, "0123456789abcdef");
	return Json.encode(text) == lower && Json.print(Text(text)) == lower
		&& JsonWire.encode(text) == '{"version":1,"value":$lower}'
		&& haxe.Json.stringify(text) == quoted(text, "0123456789ABCDEF")
		&& Json.encode(text).byteLength() == lower.byteLength() && Json.parse(lower).unwrap().asText() == text;
}

function texts():Int {
	final fills = ["a", "é", "東", "😀", " ", "~", "\x7f"];
	for (fill in fills)
		for (before in 0...18)
			for (code in 1...128) {
				final special = String.fromCharCode(code);
				if (!check([for (_ in 0...before) fill].join("") + special + fill))
					return 1;
			}
	// Runs of them, at the ends and alone.
	for (length in 0...20) {
		if (!check([for (index in 0...length) String.fromCharCode(1 + index)].join("")))
			return 2;
		if (!check([for (_ in 0...length) '"'].join("")) || !check([for (_ in 0...length) "x"].join("") + "\\"))
			return 3;
	}
	return 0;
}

function numbers():Int {
	if (Json.encode([0, -1, 9, 10, -10, 2147483647, -2147483648]) != "[0,-1,9,10,-10,2147483647,-2147483648]")
		return 10;
	final wide:Array<Int64> = [Int64.MAX, Int64.MIN, 0, -7];
	if (Json.encode(wide) != "[9223372036854775807,-9223372036854775808,0,-7]")
		return 11;
	for (value in [0.0, 1.0, -1.5, 0.1, 1e20, 1e21, 1e300, 1e-7, 123456789.0, 4503599627370496.5, 3.0e15, -0.25]) {
		if (Json.encode(value) != '$value' || Json.print(Number(value)) != printed(value))
			return 12;
	}
	for (value in [Float.NaN, Float.POSITIVE_INFINITY, Float.NEGATIVE_INFINITY]) {
		if (!refused(() -> Json.encode(value)) || !refused(() -> Json.print(Number(value)))
			|| haxe.Json.stringify(value) != "null")
			return 13;
	}
	return 0;
}

/** A `Number` reads back as one. */
function printed(value:Float):String {
	final text = '$value';
	return text.contains(".") || text.contains("e") ? text : text + ".0";
}

function refused(encode:() -> String):Bool
	return try {
		_ = encode();
		false;
	} catch (_:Exception) true;

function containers():Int {
	final a = new Leaf("a", []), b = new Leaf("b", [1]);
	final tree = new Tree([a, b], [[], [1], [], [2, 3]], ["x" => a, "y" => b], [3 => true, -4 => false], null, -5);
	if (Json.encode(tree) != '{"leaves":[{"name":"a","empty":[]},{"name":"b","empty":[1]}],"grid":[[],[1],[],[2,3]],'
		+ '"byName":{"x":{"name":"a","empty":[]},"y":{"name":"b","empty":[1]}},"byNumber":{"-4":false,"3":true},'
		+ '"none":null,"last":-5}')
		return 20;
	final none:Array<Leaf> = [], map:Map<String, Int> = [];
	if (Json.encode(none) != "[]" || Json.encode(map) != "{}" || Json.encode([[[none]]]) != "[[[[]]]]")
		return 21;
	final nested = '[{"a":[[],{}],"b":{"c":[1,"x"]}},[],2]';
	final value = Json.parse(nested).unwrap();
	if (Json.print(value) != nested || Json.encode(value) != nested
		|| Json.encode([value, value]) != '[$nested,$nested]')
		return 22;
	final dynamics:Dynamic = haxe.Json.parse(nested);
	if (haxe.Json.stringify(dynamics) != nested
		|| haxe.Json.stringify(dynamics, null, " ")
		!= '[\n {\n  "a": [\n   [],\n   {}\n  ],\n  "b": {\n   "c": [\n    1,\n    "x"\n   ]\n  }\n },\n [],\n 2\n]')
		return 23;
	final doubled = haxe.Json.stringify(dynamics, (key, item) -> item == 1 ? "one\x1f" : item);
	return doubled == '[{"a":[[],{}],"b":{"c":["one\\u001F","x"]}},[],2]' ? 0 : 24;
}

function main():Int {
	for (failed in [texts(), numbers(), containers()])
		if (failed != 0)
			return failed;
	return 42;
}
