import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.TomlDocument;
import compiler.core.TomlDocument.TomlDocumentError;
import std.json.JsonValue;

/** Manifests read through `TomlDocument`: every TOML value as a `JsonValue`, errors with line and column, and printing back. */
class TomlDocumentMain {
	static function main():Void {
		var failure = check();
		if (failure != 0)
			throw 'TomlDocument check $failure failed';
		println("PASS: TomlDocument");
	}
}

function check():Int {
	var document = TomlDocument.parse([
		"# A comment",
		"title = \"TOML \\\"example\\\" \\u00e9\\U0001F642\" # trailing comment",
		"literal = 'C:\\Users\\nodejs'",
		"bare_key-1 = 1",
		"\"quoted key\" = true",
		"site.\"google.com\" = true",
		"multi = \"\"\"",
		"Roses are red",
		"Violets are \\",
		"    blue\"\"\"",
		"raw = '''",
		"first line",
		"  'quoted' ''''",
		"quotes = \"\"\"Here are two quotation marks: \"\". Simple enough.\"\"\"\"",
		"",
		"[numbers]",
		"positive = +99",
		"negative = -17",
		"zero = 0",
		"thousands = 1_000",
		"big = 9_223_372_036_854_775_807",
		"hex = 0xDEAD_beef",
		"octal = 0o755",
		"binary = 0b1101",
		"float = -3.25e-2",
		"exponent = 5E+22",
		"infinity = -inf",
		"not_a_number = nan",
		"",
		"[dates]",
		"offset = 1979-05-27T07:32:00Z",
		"spaced = 1979-05-27 00:32:00.999999-07:00",
		"local = 1979-05-27T07:32:00",
		"day = 2024-02-29",
		"time = 07:32:00",
		"",
		"[arrays]",
		"integers = [ 1, 2, 3 ]",
		"mixed = [ \"a\", 1, [2, 3], { x = 1 } ]",
		"multiline = [",
		"  1, # one",
		"  2,",
		"]",
		"empty = []",
		"",
		"[dependencies]",
		"local = { path = \"../local\" }",
		"git = { git = \"https://example.org/a.git\", rev = \"v1\" }",
		"",
		"[a.b.c]",
		"d = 1",
		"[a]",
		"e = 2",
		"",
		"[fruit]",
		"apple.color = \"red\"",
		"apple.taste.sweet = true",
		"[fruit.apple.texture]",
		"smooth = true",
		"",
		"[[products]]",
		"name = \"Hammer\"",
		"[[products]]",
		"[[products]]",
		"name = \"Nail\"",
		"[products.size]",
		"length = 2",
	].join("\r\n"));

	if (textAt(document, "title") != "TOML \"example\" é🙂")
		return 1;
	if (textAt(document, "literal") != "C:\\Users\\nodejs")
		return 2;
	if (intAt(document, "bare_key-1") != 1 || at(document, "quoted key")?.asBool() != true)
		return 3;
	if (at(document, "site.google\\.com")?.asBool() != true)
		return 4;
	if (textAt(document, "multi") != "Roses are red\r\nViolets are blue")
		return 5;
	if (textAt(document, "raw") != "first line\r\n  'quoted' '")
		return 6;
	if (textAt(document, "quotes") != "Here are two quotation marks: \"\". Simple enough.\"")
		return 7;
	if (intAt(document, "numbers.positive") != 99 || intAt(document, "numbers.negative") != -17
		|| intAt(document, "numbers.zero") != 0 || intAt(document, "numbers.thousands") != 1000)
		return 8;
	if (at(document, "numbers.big")?.asInteger() != Int64.parse("9223372036854775807").unwrap()
		|| numberAt(document, "numbers.hex") != 3735928559.0 || intAt(document, "numbers.octal") != 493
		|| intAt(document, "numbers.binary") != 13)
		return 9;
	var notANumber = numberAt(document, "numbers.not_a_number");
	if (numberAt(document, "numbers.float") != -0.0325 || numberAt(document, "numbers.exponent") != 5e22
		|| numberAt(document, "numbers.infinity") != Math.NEGATIVE_INFINITY || notANumber == null
		|| !Math.isNaN(notANumber))
		return 10;
	if (!dateIs(at(document, "dates.offset"), "1979-05-27T07:32:00Z")
		|| !dateIs(at(document, "dates.spaced"), "1979-05-27 00:32:00.999999-07:00")
		|| !dateIs(at(document, "dates.local"), "1979-05-27T07:32:00")
		|| !dateIs(at(document, "dates.day"), "2024-02-29") || !dateIs(at(document, "dates.time"), "07:32:00")
		|| JsonValues.table(at(document, "dates.day")) != null)
		return 11;
	var mixed = listAt(document, "arrays.mixed");
	if (listAt(document, "arrays.integers").length != 3 || mixed.length != 4 || mixed[0].asText() != "a"
		|| mixed[2].at(1)?.asInteger() != 3 || intAt(mixed[3], "x") != 1)
		return 12;
	if (listAt(document, "arrays.multiline").length != 2 || listAt(document, "arrays.empty").length != 0)
		return 13;
	if (textAt(document, "dependencies.local.path") != "../local" || textAt(document, "dependencies.git.rev") != "v1")
		return 14;
	if (intAt(document, "a.b.c.d") != 1 || intAt(document, "a.e") != 2)
		return 15;
	if (textAt(document, "fruit.apple.color") != "red" || at(document, "fruit.apple.taste.sweet")?.asBool() != true
		|| at(document, "fruit.apple.texture.smooth")?.asBool() != true)
		return 16;
	var products = listAt(document, "products");
	if (products.length != 3 || textAt(products[0], "name") != "Hammer" || products[1].asObject()?.length != 0
		|| intAt(products[2], "size.length") != 2)
		return 17;

	// Invalid documents: the message's position, then a fragment of its reason.
	var invalid:Array<Array<String>> = [
		["a = 1\na = 2", "2:1", "defined twice"],
		["[t]\n[t]", "2:2", "already defined"],
		["a.b = 1\n[a.b]", "2:2", "already defined"],
		["[x.y]\nz = 1\n[x]\ny.z = 2", "4:1", "cannot be extended"],
		["[a]\nb = 1\n[a.b]", "3:2", "already defined"],
		["t = {a = 1}\n[t]", "2:2", "already defined"],
		["t = {a = 1}\nt.b = 2", "2:1", "cannot be extended"],
		["a = [1]\n[[a]]", "2:3", "not as an array of tables"],
		["key = \"unterminated", "1:7", "unterminated"],
		["key = \"line\nbreak\"", "1:12", "cannot span lines"],
		["key = \"\\x\"", "1:8", "unknown escape"],
		["key = \"\\uD800\"", "1:8", "not a Unicode scalar"],
		["key = 01", "1:7", "leading zeros"],
		["key = 1__0", "1:7", "invalid value"],
		["key = 1.", "1:7", "fraction"],
		["key = 9223372036854775808", "1:7", "64 bits"],
		["key = 0x8000000000000000", "1:7", "64 bits"],
		["key = 2023-02-29", "1:7", "invalid date"],
		["key = 25:00:00", "1:7", "invalid time"],
		["key = { a = 1, }", "1:16", "expected a key"],
		["key = { a = 1\n}", "1:14", "expected , or }"],
		["key = [1 2]", "1:10", "expected , or ]"],
		["key = tru", "1:7", "invalid value"],
		["key = 1 2", "1:9", "end of the line"],
		["key =", "1:6", "end of the document"],
		["= 1", "1:1", "expected a key"],
		["[a]]", "1:4", "end of the line"],
		["[[a]", "1:5", "expected ]]"],
		["é = 1", "1:1", "expected a key"],
		["s = 'é' x", "1:9", "end of the line"],
		["a = 1\rb = 2", "1:6", "carriage return"],
		["k = \"\"\"a\"\"\"\"\"\"", "1:9", "too many quotes"],
	];
	for (index in 0...invalid.length) {
		var item = invalid[index], position = null, message = null;
		try {
			TomlDocument.parse(item[0]);
		} catch (error:TomlDocumentError) {
			position = '${error.line}:${error.column}';
			message = error.reason;
		}
		if (position != item[1] || message == null || !message.contains(item[2]))
			return 100 + index;
	}

	// Printing: the document reads back to the same values, sections and inline tables where expected.
	var printed = TomlDocument.print(TomlDocument.parse([
		"version = 1",
		"name = \"tab\\there \\\"quoted\\\" é\"",
		"list = [\"a\", \"b\"]",
		"ratio = 0.5",
		"whole = 2.0",
		"large = 5_000_000_000",
		"when = 2024-01-02",
		"[dependencies]",
		"b = { git = \"g\", rev = \"r\" }",
		"\"needs quotes\" = { path = \"../x\" }",
		"[native.cmake]",
		"source = \"cmake\"",
	].join("\n")), [
		"version",
		"name"
	]);
	var expected = [
		"version = 1",
		"name = \"tab\\there \\\"quoted\\\" é\"",
		"large = 5000000000",
		"list = [\"a\", \"b\"]",
		"ratio = 0.5",
		"when = 2024-01-02",
		"whole = " + (((2.0:Dynamic) is Int) ? "2" : "2.0"),
		"",
		"[dependencies]",
		"b = { git = \"g\", rev = \"r\" }",
		"\"needs quotes\" = { path = \"../x\" }",
		"",
		"[native]",
		"cmake = { source = \"cmake\" }",
		""
	].join("\n");
	if (printed != expected)
		return 30;
	var reread = TomlDocument.parse(printed);
	if (textAt(reread, "name") != "tab\there \"quoted\" é" || numberAt(reread, "large") != 5000000000.0
		|| textAt(reread, "dependencies.needs quotes.path") != "../x"
		|| textAt(reread, "native.cmake.source") != "cmake")
		return 31;

	// Printing arrays of tables (`[[section]]`) and arrays of arrays (multi-line).
	var workspacePrinted = TomlDocument.print(TomlDocument.parse([
		"version = 1",
		"[layering]",
		"layers = [[\"low\"], [\"mid\", \"high\"]]",
		"[[projects]]",
		"path = \"a/haxeon.toml\"",
		"name = \"a\"",
		"[[projects]]",
		"path = \"b/haxeon.toml\"",
		"tags = [\"slow\"]",
	].join("\n")), [
		"version",
		"layering",
		"layers",
		"projects",
		"path",
		"name",
		"tags"
	]);
	var workspaceExpected = [
		"version = 1",
		"",
		"[layering]",
		"layers = [",
		"  [\"low\"],",
		"  [\"mid\", \"high\"],",
		"]",
		"",
		"[[projects]]",
		"path = \"a/haxeon.toml\"",
		"name = \"a\"",
		"",
		"[[projects]]",
		"path = \"b/haxeon.toml\"",
		"tags = [\"slow\"]",
		""
	].join("\n");
	if (workspacePrinted != workspaceExpected)
		return 32;
	var rereadWorkspace = TomlDocument.parse(workspacePrinted),
		rereadProjects = listAt(rereadWorkspace, "projects"),
		rereadLayers = listAt(rereadWorkspace, "layering.layers");
	if (rereadProjects.length != 2 || textAt(rereadProjects[0], "name") != "a"
		|| listAt(rereadProjects[1], "tags")[0].asText() != "slow" || rereadLayers.length != 2
		|| rereadLayers[1].at(1)?.asText() != "high")
		return 33;

	// JSON reads into the same values: of a repeated name the last wins, in the first's place.
	var json = JsonValues.parse('{"a":1,"b":2.0,"a":3,"n":null}');
	if (intAt(json, "a") != 3 || at(json, "b")?.asInteger() != null || numberAt(json, "b") != 2.0
		|| json.asObject()?.fieldAt(0)?.name != "a" || at(json, "n") != null
		|| TomlDocument.print(json) != "a = 3\nb = 2.0\n")
		return 34;
	return 0;
}

/** The value at `path` of `value`, its names split by dots (`\\.` is a dot in a name), or null. */
function at(value:JsonValue, path:String):Null<JsonValue> {
	var found:Null<JsonValue> = value;
	for (name in path.replace("\\.", "\u0001").split("."))
		found = found?.field(name.replace("\u0001", "."));
	return JsonValues.present(found);
}

function textAt(value:JsonValue, path:String):Null<String>
	return at(value, path)?.asText();

function intAt(value:JsonValue, path:String):Null<Int>
	return JsonText.intOf(at(value, path));

function numberAt(value:JsonValue, path:String):Null<Float>
	return at(value, path)?.asNumber();

function listAt(value:JsonValue, path:String):Array<JsonValue>
	return at(value, path)?.asList() ?? [];

function dateIs(value:Null<JsonValue>, text:String):Bool
	return JsonValues.dateTimeText(value) == text;
