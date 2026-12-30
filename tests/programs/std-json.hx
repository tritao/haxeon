// std.json: the pull reader's tokens, the tree Json.parse builds on it, integers kept apart from other numbers,
// repeated names refused, errors with their positions, the depth limit, lookup in a large object, the typed field
// accessors and printing.
import std.json.Json;
import std.json.JsonError;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonReader;
import std.json.JsonToken;
import std.json.JsonValue;

function roundTrip(text:String):String
	return Json.print(Json.parse(text).unwrap());

function error(text:String):String
	return switch Json.parse(text) {
		case Ok(value): 'Ok($value)';
		case Err(UnexpectedEnd): "UnexpectedEnd";
		case Err(Unexpected(at)): 'Unexpected(${at.offset()})';
		case Err(NumberOutOfRange(at)): 'NumberOutOfRange(${at.offset()})';
		case Err(DuplicateField(name, at)): 'DuplicateField($name, ${at.offset()})';
		case Err(TooDeep(_)): "TooDeep";
	}

function tokens(text:String):String {
	var reader = new JsonReader(text), read:Array<String> = [];
	while (true) {
		var token = reader.next();
		read.push('$token');
		if (token.match(End | Failed(_)))
			return read.join(" ");
	}
}

// JsonObject's typed accessors: each answers its own JSON type and null for a missing field, `null` or another type.
function accessors():Int {
	var object =
		Json.parse('{"s": "x", "t": true, "f": false, "i": 7, "neg": -2147483648, "max": 2147483647,
		"over": 2147483648, "under": -2147483649, "whole": 3.0, "frac": 2.5, "bigf": 3e9, "negf": -2147483648.0,
		"exp": 1e2, "o": {"a": 1}, "l": [1, "y"], "n": null}')
		.unwrap().asObject();
	if (object == null)
		return 12;
	if (!object.has("s") || !object.has("n") || object.has("missing") || object.has("a"))
		return 13;
	if (object.string("s") != "x" || object.string("t") != null || object.string("n") != null
		|| object.string("missing") != null || object.string("l") != null)
		return 14;
	if (object.bool("t") != true || object.bool("f") != false || object.bool("s") != null || object.bool("n") != null
		|| object.bool("i") != null || object.bool("missing") != null)
		return 15;
	if (object.number("i") != 7.0 || object.number("frac") != 2.5 || object.number("over") != 2147483648.0
		|| object.number("s") != null || object.number("n") != null || object.number("missing") != null)
		return 16;
	if (object.int("i") != 7 || object.int("neg") != -2147483648 || object.int("max") != 2147483647
		|| object.int("whole") != 3 || object.int("negf") != -2147483648 || object.int("exp") != 100
		|| object.int("over") != null || object.int("under") != null || object.int("frac") != null
		|| object.int("bigf") != null || object.int("s") != null || object.int("t") != null
		|| object.int("n") != null || object.int("missing") != null)
		return 17;
	var inner = object.object("o");
	if (inner == null || inner.int("a") != 1 || object.object("l") != null || object.object("n") != null
		|| object.object("missing") != null)
		return 18;
	var items = object.array("l");
	if (items == null || items.length != 2 || items[1].asText() != "y" || object.array("o") != null
		|| object.array("n") != null || object.array("missing") != null)
		return 19;
	var built = JsonObject.of([
		new JsonField("nan", Number(Float.NaN)), new JsonField("inf", Number(Float.POSITIVE_INFINITY)),
		new JsonField("ninf", Number(Float.NEGATIVE_INFINITY)), new JsonField("tiny", Number(-0.5))
	]);
	if (built.int("nan") != null || built.int("inf") != null || built.int("ninf") != null || built.int("tiny") != null)
		return 20;
	// Above the scan limit the accessors look up through the index.
	var large = JsonObject.of([
		for (index in 0...20)
			new JsonField('k$index', index % 2 == 0 ? Integer(index) : Text('v$index'))
	]);
	if (!large.has("k19") || large.has("k20") || large.int("k18") != 18 || large.int("k19") != null
		|| large.string("k19") != "v19" || large.string("k18") != null || large.number("k0") != 0.0
		|| large.bool("k1") != null || large.object("k2") != null || large.array("k3") != null
		|| large.int("k20") != null)
		return 21;
	return 0;
}

function main():Int {
	if (roundTrip(' { "a" : [1, 2.5, -0.25e2, 1.0, true, false, null], "b": {} , "c": [] } ')
		!= '{"a":[1,2.5,-25.0,1.0,true,false,null],"b":{},"c":[]}')
		return 1;
	if (roundTrip('"q\\" b\\\\ s\\/ \\b\\f\\n\\r\\t \\u0041\\u00e9 \\ud83d\\ude00 é😀"')
		!= '"q\\" b\\\\ s/ \\b\\f\\n\\r\\t Aé 😀 é😀"')
		return 2;
	var parsed = Json.parse('{"name": "x", "n": 9007199254740993, "f": 3.5, "list": [10, 20]}').unwrap();
	if (parsed.field("name")?.asText() != "x" || parsed.field("n")?.asInteger() != 9007199254740993
		|| parsed.field("f")?.asInteger() != null || parsed.field("f")?.asNumber() != 3.5
		|| parsed.field("none") != null
		|| parsed.field("list")?.at(1)?.asInteger() != 20 || parsed.field("list")?.at(2) != null
		|| parsed.asList() != null)
		return 3;
	if (!Json.parse("99999999999999999999").unwrap().match(Number(1e20))
		|| !Json.parse("-0").unwrap().match(Integer(0)))
		return 4;
	if (error("") != "UnexpectedEnd" || error("[1,") != "UnexpectedEnd" || error("[1,]") != "Unexpected(3)"
		|| error("01") != "Unexpected(1)" || error("1.") != "UnexpectedEnd" || error("{\"a\" 1}") != "Unexpected(5)"
		|| error("tru") != "Unexpected(0)" || error("\"\\x\"") != "Unexpected(1)"
		|| error("\"\\ud800\"") != "Unexpected(1)"
		|| error("\"\\udc00\"") != "Unexpected(1)" || error("1e400") != "NumberOutOfRange(0)"
		|| error("[] x") != "Unexpected(3)" || error("\"a\nb\"") != "Unexpected(2)" || error("{,}") != "Unexpected(1)"
		|| error('{"a": 1, "b": {"a": 2}, "a": 3}') != "DuplicateField(a, 24)")
		return 5;
	var nested = [for (_ in 0...512) "["].join("") + [for (_ in 0...512) "]"].join("");
	// Reading and printing keep their own stacks, so a depth the limit allows needs no call stack.
	var deep = [for (_ in 0...10000) "[{\"a\":"].join("") + "1" + [for (_ in 0...10000) "}]"].join("");
	if (error("[" + nested + "]") != "TooDeep" || roundTrip(nested) != nested || Json.parse("[[1]]", 1).isOk()
		|| Json.print(Json.parse(deep, 20000).unwrap()) != deep)
		return 6;
	if (tokens('{"a": [1, "x"], "b": null}')
		!= "ObjectStart Name(a) ListStart Integer(1) Text(x) ListEnd Name(b) Null ObjectEnd End"
		|| tokens("[1 2]") != "ListStart Integer(1) Failed(Unexpected(3))")
		return 7;
	var many = [for (index in 0...20) '"k$index": $index'].join(", "), large = Json.parse('{$many}').unwrap();
	if (large.field("k0")?.asInteger() != 0 || large.field("k19")?.asInteger() != 19 || large.field("k20") != null
		|| error('{$many, "k7": 0}') == "Ok" || !error('{$many, "k7": 0}').startsWith("DuplicateField(k7,"))
		return 8;
	var repeating = new JsonReader('{"a": 1, "a": 2}', 512, true), seen = [];
	while (true) {
		var token = repeating.next();
		seen.push('$token');
		if (token.match(End) || token.match(Failed(_)))
			break;
	}
	if (seen.join(" ") != "ObjectStart Name(a) Integer(1) Name(a) Integer(2) ObjectEnd End")
		return 9;
	var value = JsonValue.Object(JsonObject.of([
		new JsonField("text", Text("a\u0001")),
		new JsonField("items", List([Integer(1), Number(0.5), JsonValue.Null])),
		new JsonField("empty", List([]))
	]));
	if (Json.print(value, "  ")
		!= '{\n  "text": "a\\u0001",\n  "items": [\n    1,\n    0.5,\n    null\n  ],\n  "empty": []\n}')
		return 9;
	if ('$value' != '{"text":"a\\u0001","items":[1,0.5,null],"empty":[]}')
		return 10;
	var typed = accessors();
	if (typed != 0)
		return typed;
	var refused = try {
		JsonObject.of([new JsonField("a", JsonValue.Null), new JsonField("a", JsonValue.Null)]);
		false;
	} catch (_:Exception) true;
	return refused ? 42 : 11;
}
