import std.bytes.Bytes;
import std.json.Json;
import std.json.JsonValue;
import std.wire.JsonSchema;

// JsonSchema.of<T>() describes what Json.encode writes for a T: each value below is encoded, checked against its type's
// schema, and decoded from the same text.

/** Where a robot stands. */
struct Position {
	/** Metres east. */
	public final x:Float;
	/**
	 * Metres north,
	 * measured from the door.
	 *
	 * @see Position.x
	 */
	public final y:Float;
	public final floor:Int = 0;
}

/** The colours it can show. */
enum Colour:String {
	Red = "red";
	Green = "green";
}

enum Level:Int {
	Low = 1;
	High = 10;
}

enum abstract Unit(String) {
	var Metre = "m";
	var Foot = "ft";
}

enum abstract Access(Int) implements std.Flags {
	var Read = 1;
	var Write = 2;
}

enum Mode {
	/** Does nothing. */
	Idle;
	@:name("run") Running;
}

enum Order {
	Stop;
	/** Goes somewhere. */
	Go(to:Position, speed:Null<Float>);
}

@:wire(tag = "kind")
enum Event {
	Started;
	/** Someone spoke. */
	@:rename("said") Spoke(text:String, volume:Null<Int>);
}

/** A robot's settings. */
class Robot {
	/** Shown on its screen. */
	@:name("display_name") public final displayName:String;
	public final position:Position;
	/** Its last stop. */
	public final last:Null<Position>;
	public final serial:Int64;
	public final key:Bytes;
	public var enabled:Bool = true;
	@:omitNull public final note:Null<String>;
	public final colours:Array<Colour>;
	public final counts:Map<String, Int>;
	public final names:Map<Int, String>;
	public final modes:Map<Mode, Bool>;
	public final extra:JsonValue;

	public function new(displayName:String, position:Position, last:Null<Position>, note:Null<String>) {
		this.displayName = displayName;
		this.position = position;
		this.last = last;
		this.note = note;
		serial = 5000000000;
		key = Bytes.ofString("key");
		colours = [Red, Green];
		counts = ["a" => 1];
		names = [-1 => "minus", 2 => "two"];
		modes = [Running => true];
		extra = List([Null, Integer(3)]);
	}
}

abstract Metres(Float) from Float to Float {}

/** Its literals are converted, so none is the value. */
abstract Cents(Int) to Int {
	inline function new(value:Int)
		this = value;

	@:from public static inline function ofEuros(euros:Int):Cents
		return new Cents(euros * 100);
}

class Defaults {
	public final segments:Int = 32;
	/** Shown on it. */
	public final label:String = "a \"box\"";
	public final enabled:Bool = false;
	public final scale:Float = 1.0;
	@:name("off_set") @:min(-2) public final offset:Null<Float> = -0.5;
	public final mask:Int = 0xFFFFFFFF;
	public final wide:Int64 = 0xFFFFFFFF;
	public final low:Int64 = -5000000000;
	public final parent:Null<String> = null;
	public final length:Metres = 2.5;
	// Not literals of the field's type: they are left out of the schema.
	public final colour:Colour = Red;
	public final tags:Array<String> = ["a"];
	public final price:Cents = 3;

	public function new() {}
}

/** What to search for. */
typedef Search = {
	/** The words. */
	final words:Array<String>;
	/** At most this many. */
	final ?limit:Int;
	var ?after:String;
}

function schemaOf<T>():String
	return JsonSchema.toJson<T>();

/** Whether `value` fits `schema`, for the keywords the compiler writes; a keyword not known here fails. */
function fits(schema:JsonValue, value:JsonValue):Bool {
	for (keyword in schema.asObject() ?? throw Exception("a schema is an object")) {
		final wanted = keyword.value;
		final ok = switch keyword.name {
			case "type":
				switch wanted.asText() ?? "" {
					case "null": value.match(Null);
					case "boolean": value.match(Bool(_));
					case "integer": value.match(Integer(_));
					case "number": value.asNumber() != null;
					case "string": value.asText() != null;
					case "array": value.asList() != null;
					case "object": value.asObject() != null;
					case _: false;
				}
			case "title" | "description" | "contentEncoding" | "default": true;
			case "anyOf": [for (option in wanted.asList() ?? []) if (fits(option, value)) 1].length > 0;
			case "oneOf": [for (option in wanted.asList() ?? []) if (fits(option, value)) 1].length == 1;
			case "enum": [for (option in wanted.asList() ?? []) if (option.toString() == value.toString()) 1].length
				== 1;
			case "const": wanted.toString() == value.toString();
			case "items": (value.asList() ?? []).all(item -> fits(wanted, item));
			case "prefixItems":
				final items = value.asList() ?? [], schemas = wanted.asList() ?? [];
				[for (index in 0...schemas.length) if (index < items.length && !fits(schemas[index], items[index])) 1]
					.length == 0;
			case "minItems": (wanted.asInteger()?.toInt() ?? 0) <= (value.asList() ?? []).length;
			case "maxItems": (wanted.asInteger()?.toInt() ?? 0) >= (value.asList() ?? []).length;
			case "required": (wanted.asList() ?? []).all(name -> value.field(name.asText() ?? "") != null);
			case "properties":
				var all = true;
				for (property in wanted.asObject() ?? throw Exception("properties")) {
					final held = value.field(property.name);
					if (held != null && !fits(property.value, held))
						all = false;
				}
				all;
			case "additionalProperties":
				var all = true;
				for (field in value.asObject() ?? throw Exception("an object"))
					if (schema.field("properties")?.field(field.name) == null
						&& (wanted.match(Bool(false)) || !fits(wanted, field.value)))
						all = false;
				all;
			case "propertyNames": true;
			case _: false;
		}
		if (!ok)
			return false;
	}
	return true;
}

var failures = 0;

function expect(name:String, actual:String, expected:String):Void
	if (actual != expected) {
		failures++;
		println('$name:\n  got      $actual\n  expected $expected');
	}

function expectFit(name:String, schema:JsonValue, text:String, fit:Bool = true):Void
	if (fits(schema, Json.parse(text).unwrap()) != fit) {
		failures++;
		println('$name: $text ${fit ? "does not fit" : "fits"} $schema');
	}

function propertyOf(schema:JsonValue, name:String):String
	return schema.field("properties")?.field(name)?.toString() ?? "";

function main():Int {
	expect("Bool", JsonSchema.toJson<Bool>(), '{"type":"boolean"}');
	expect("Int", JsonSchema.toJson<Int>(), '{"type":"integer"}');
	expect("Int64", JsonSchema.toJson<Int64>(), '{"type":"integer"}');
	expect("Float", JsonSchema.toJson<Float>(), '{"type":"number"}');
	expect("String", JsonSchema.toJson<String>(), '{"type":"string"}');
	expect("Bytes", JsonSchema.toJson<Bytes>(), '{"type":"string","contentEncoding":"base64"}');
	expect("JsonValue", JsonSchema.toJson<JsonValue>(), '{}');
	expect("Null", JsonSchema.toJson<Null<Int>>(), '{"anyOf":[{"type":"integer"},{"type":"null"}]}');
	expect("Array", JsonSchema.toJson<Array<Null<String>>>(),
		'{"type":"array","items":{"anyOf":[{"type":"string"},{"type":"null"}]}}');
	expect("Map", JsonSchema.toJson<Map<String, Array<Bool>>>(),
		'{"type":"object","additionalProperties":{"type":"array","items":{"type":"boolean"}}}');
	expect("Map<Int>", JsonSchema.toJson<Map<Int, Bool>>(),
		'{"type":"object","propertyNames":{"pattern":"^-?[0-9]+$$"},"additionalProperties":{"type":"boolean"}}');
	expect("Map<Mode>", JsonSchema.toJson<Map<Mode, Bool>>(),
		'{"type":"object","propertyNames":{"enum":["Idle","run"]},"additionalProperties":{"type":"boolean"}}');
	expect("Colour", JsonSchema.toJson<Colour>(),
		'{"type":"string","enum":["red","green"],"description":"The colours it can show."}');
	expect("Level", JsonSchema.toJson<Level>(), '{"type":"integer","enum":[1,10]}');
	expect("Unit", JsonSchema.toJson<Unit>(), '{"type":"string","enum":["m","ft"]}');
	expect("Access", JsonSchema.toJson<Access>(), '{"type":"integer"}');
	final position =
		'{"type":"object","properties":{"x":{"type":"number","description":"Metres east."},"y":{"type":"number","description":"Metres north,\\nmeasured from the door."},"floor":{"type":"integer","default":0}},"required":["x","y"],"additionalProperties":false,"title":"Position","description":"Where a robot stands."}';
	expect("Position", JsonSchema.toJson<Position>(), position);
	expect("of", JsonSchema.of<Position>().toString(), position);
	expect("generic", schemaOf<Array<Position>>(), '{"type":"array","items":$position}');
	expect("Mode", JsonSchema.toJson<Mode>(),
		'{"oneOf":[{"type":"object","properties":{"Idle":{"type":"array","maxItems":0}},"required":["Idle"],"additionalProperties":false,"description":"Does nothing."},{"type":"object","properties":{"run":{"type":"array","maxItems":0}},"required":["run"],"additionalProperties":false}],"title":"Mode"}');
	expect("Order", JsonSchema.toJson<Order>(),
		'{"oneOf":[{"type":"object","properties":{"Stop":{"type":"array","maxItems":0}},"required":["Stop"],"additionalProperties":false},{"type":"object","properties":{"Go":{"type":"array","prefixItems":[$position,{"anyOf":[{"type":"number"},{"type":"null"}]}],"minItems":2,"maxItems":2}},"required":["Go"],"additionalProperties":false,"description":"Goes somewhere."}],"title":"Order"}');
	expect("Event", JsonSchema.toJson<Event>(),
		'{"oneOf":[{"type":"object","properties":{"kind":{"const":"Started"}},"required":["kind"],"additionalProperties":false},{"type":"object","properties":{"kind":{"const":"said"},"text":{"type":"string"},"volume":{"anyOf":[{"type":"integer"},{"type":"null"}]}},"required":["kind","text"],"additionalProperties":false,"description":"Someone spoke."}],"title":"Event"}');
	expect("Search", JsonSchema.toJson<Search>(),
		'{"type":"object","properties":{"words":{"type":"array","items":{"type":"string"},"description":"The words."},"limit":{"anyOf":[{"type":"integer"},{"type":"null"}],"description":"At most this many."},"after":{"anyOf":[{"type":"string"},{"type":"null"}]}},"required":["words"],"additionalProperties":false,"title":"Search","description":"What to search for."}');

	expect("Defaults", JsonSchema.toJson<Defaults>(),
		'{"type":"object","properties":{"segments":{"type":"integer","default":32},"label":{"type":"string","default":"a \\"box\\"","description":"Shown on it."},"enabled":{"type":"boolean","default":false},"scale":{"type":"number","default":1},"off_set":{"anyOf":[{"type":"number","minimum":-2},{"type":"null"}],"default":-0.5},"mask":{"type":"integer","default":-1},"wide":{"type":"integer","default":4294967295},"low":{"type":"integer","default":-5000000000},"parent":{"anyOf":[{"type":"string"},{"type":"null"}],"default":null},"length":{"type":"number","default":2.5},"colour":{"type":"string","enum":["red","green"],"description":"The colours it can show."},"tags":{"type":"array","items":{"type":"string"}},"price":{"type":"integer","description":"Its literals are converted, so none is the value."}},"additionalProperties":false,"title":"Defaults"}');
	// Each default is what the decoder gives for a missing field.
	expect("Defaults decoded", Json.encode(Json.decode<Defaults>("{}").unwrap()), Json.encode(Defaults()));

	final robotSchema = JsonSchema.of<Robot>();
	expect("Robot required", robotSchema.field("required")?.toString() ?? "",
		'["display_name","position","serial","key","colours","counts","names","modes","extra"]');
	expect("Robot title", robotSchema.field("title")?.asText() ?? "", "Robot");
	expect("Robot description", robotSchema.field("description")?.asText() ?? "", "A robot's settings.");
	expect("Robot field", propertyOf(robotSchema, "display_name"),
		'{"type":"string","description":"Shown on its screen."}');
	expect("Robot nested", propertyOf(robotSchema, "position"), position);
	expect("Robot last", propertyOf(robotSchema, "last"),
		'{"anyOf":[$position,{"type":"null"}],"description":"Its last stop."}');

	final here = Position(1.5, 2.0);
	final robot = Json.encode(Robot("Ada", here, null, null));
	expectFit("Robot", robotSchema, robot);
	expectFit("Robot full", robotSchema, Json.encode(Robot("Ada", here, here, "note")));
	expectFit("Robot renamed", robotSchema, robot.replace("display_name", "displayName"), false);
	expect("Robot round trip", Json.encode(Json.decode<Robot>(robot).unwrap()), robot);
	for (mode in [Idle, Running]) {
		expectFit("Mode", JsonSchema.of<Mode>(), Json.encode(mode));
		expect("Mode round trip", '${Json.decode<Mode>(Json.encode(mode)).unwrap()}', '$mode');
	}
	expectFit("Mode text", JsonSchema.of<Mode>(), '"Idle"', false);
	for (order in [Stop, Go(here, null), Go(here, 2.0)])
		expectFit("Order", JsonSchema.of<Order>(), Json.encode(order));
	expectFit("Order short", JsonSchema.of<Order>(), '{"Go":[]}', false);
	for (event in [Started, Spoke("hi", null), Spoke("hi", 3)])
		expectFit("Event", JsonSchema.of<Event>(), Json.encode(event));
	expectFit("Unit", JsonSchema.of<Unit>(), Json.encode(Unit.Foot));
	expectFit("Unit other", JsonSchema.of<Unit>(), '"mile"', false);
	expectFit("Result", JsonSchema.of<Result<Void, Colour>>(), Json.encode((Ok():Result<Void, Colour>)));
	expectFit("Result error", JsonSchema.of<Result<Void, Colour>>(), Json.encode((Err(Red):Result<Void, Colour>)));
	return failures == 0 ? 42 : 1;
}
