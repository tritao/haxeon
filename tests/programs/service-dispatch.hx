import std.json.Json;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;
import std.wire.WireFailure;

// ServiceDispatch.of<Service>(implementation) calls with JSON the implementation the program also calls directly, with typed
// values and no JSON.

struct Size {
	/** In metres. */
	public final width:Int;
	public final height:Int;
}

struct ResizeRoom {
	/** The room to resize. */
	public final room:String;
	public final size:Size;
	public final note:Null<String>;
	public final snap:Bool = true;
}

struct Room {
	public final name:String;
	public final area:Int;
}

enum RoomError {
	Unknown(name:String);
	TooSmall;
}

typedef Outcome<T> = Result<T, RoomError>;

abstract Metres(Float) from Float to Float {}

abstract Title(String) from String to String {}

/** Its literals are converted, so none is the value. */
abstract Cents(Int) to Int {
	inline function new(value:Int)
		this = value;

	@:from public static inline function ofEuros(euros:Int):Cents
		return new Cents(euros * 100);
}

typedef MaybeMetres = Null<Metres>;

/** The rooms of a house. */
interface Rooms {
	/**
	 * Resizes one room.
	 *
	 * Fails for a room that does not exist.
	 * @param request what to resize
	 */
	@:mutating
	@:name("arch.resize_room")
	function resize(request:ResizeRoom):Outcome<Room>;

	/** How many rooms there are. */
	@:readOnly function count():Int;

	/**
	 * Adds a room.
	 * @param name what to call it
	 */
	function add(name:String, width:Int, height:Int = 2, ?owner:String):Room;

	@:readOnly
	function find(name:String):Null<Room>;

	function remove(name:String):Result<Void, String>;

	function clear():Void;

	function scale(sizes:Array<Size>, by:Null<Float>):Array<Int>;

	@:readOnly function crash():Int;

	function echo(value:JsonValue):JsonValue;

	function lock(door:Int):Result<Int, Lock>;

	function enter(nothing:Nothing):Nothing;

	/** @param label what it reads */
	function build(segments:Int = 32, label:String = "a \"box\"", enabled:Bool = false, scale:Float = 1.0,
			offset:Float = -0.5,
			serial:Int64 = 0xFFFFFFFF, parent:Null<String> = null):String;

	function stretch(length:Metres = 2.5):Result<Metres, String>;
	function furnish(width:Metres = 2, depth:Null<Metres> = -1.5, height:MaybeMetres = 3.5, title:Title = "desk",
			price:Cents = 3):String;

	function tally(counts:Map<String, Int>, sizes:Map<String, Size>):Int;
}

struct Nothing {}

/** An error `Json.encode` does not take: it holds a function, and extends another class. */
class Lock extends Exception {
	public final release:() -> Void = () -> {};
}

class House implements Rooms {
	public final rooms:Map<String, Int> = ["hall" => 6];
	public var calls = 0;
	public var received:Null<ResizeRoom> = null;

	public function new() {}

	public function resize(request:ResizeRoom):Outcome<Room> {
		calls++;
		received = request;
		if (!rooms.exists(request.room))
			return Err(Unknown(request.room));
		final area = request.size.width * request.size.height;
		if (area < 1)
			return Err(TooSmall);
		rooms.set(request.room, area);
		return Ok(Room(request.room, area));
	}

	public function count():Int
		return [for (name in rooms.keys()) name].length;

	public function add(name:String, width:Int, height:Int = 2, ?owner:String):Room {
		calls++;
		final shown = owner == null ? name : '$owner\'s $name';
		rooms.set(shown, width * height);
		return Room(shown, width * height);
	}

	public function find(name:String):Null<Room> {
		final area = rooms.get(name);
		return area == null ? null : Room(name, area);
	}

	public function remove(name:String):Result<Void, String> {
		if (!rooms.exists(name))
			return Err('no room $name');
		rooms.remove(name);
		return Ok();
	}

	public function clear():Void
		rooms.clear();

	public function scale(sizes:Array<Size>, by:Null<Float>):Array<Int>
		return [for (size in sizes)(size.width * size.height * (by ?? 1.0)).toInt()];

	public function crash():Int
		throw WireFailure(Malformed("the method's own"));

	public function echo(value:JsonValue):JsonValue
		return value;

	public function lock(door:Int):Result<Int, Lock>
		return door == 0 ? Err(Lock("jammed")) : Ok(door);

	public function enter(nothing:Nothing):Nothing
		return nothing;

	public function build(segments:Int = 32, label:String = "a \"box\"", enabled:Bool = false, scale:Float = 1.0,
			offset:Float = -0.5, serial:Int64 = 0xFFFFFFFF, parent:Null<String> = null):String
		return '$segments $label $enabled ${scale == 1.0} $offset $serial $parent';

	public function stretch(length:Metres = 2.5):Result<Metres, String>
		return (length:Float) > 100 ? Err("too long") : Ok(length);

	public function furnish(width:Metres = 2, depth:Null<Metres> = -1.5, height:MaybeMetres = 3.5,
			title:Title = "desk", price:Cents = 3):String
		return '${(width:Float) == 2.0} $depth $height ${(title:String)} ${(price:Int)}';

	public function tally(counts:Map<String, Int>, sizes:Map<String, Size>):Int {
		calls++;
		return [for (name in counts.keys()) name].length + [for (name in sizes.keys()) name].length;
	}
}

var failures = 0;

function expect(name:String, actual:String, expected:String):Void
	if (actual != expected) {
		failures++;
		println('$name:\n  got      $actual\n  expected $expected');
	}

function main():Int {
	final house = House();
	final methods = ServiceDispatch.of<Rooms>(house);
	final byName = [for (method in methods) method.name => method];
	function method(name:String):ServiceMethodInfo
		return byName.get(name) ?? throw Exception('no method $name');
	function call(name:String, input:String):String
		return switch method(name).invokeJson(Json.parse(input).unwrap()) {
			case Ok(value): value.toString();
			case Err(InvalidArgs(message)): 'invalid: $message';
			case Err(HandlerError(message, data)): 'error: $message ${data == null ? "-" : data.toString()}';
		}

	expect("names", [for (entry in methods) entry.name].join(","),
		"arch.resize_room,count,add,find,remove,clear,scale,crash,echo,lock,enter,build,stretch,furnish,tally");
	expect("read only", [for (entry in methods) if (entry.readOnly) entry.name].join(","), "count,find,crash");
	expect("doc", method("arch.resize_room").doc, "Resizes one room.\n\nFails for a room that does not exist.");
	expect("one-line doc", method("count").doc, "How many rooms there are.");
	expect("no doc", method("find").doc, "");

	expect("record input", method("arch.resize_room").inputSchema.toString(),
		'{"type":"object","properties":{"room":{"type":"string","description":"The room to resize."},"size":{"type":"object","properties":{"width":{"type":"integer","description":"In metres."},"height":{"type":"integer"}},"required":["width","height"],"additionalProperties":false,"title":"Size"},"note":{"anyOf":[{"type":"string"},{"type":"null"}]},"snap":{"type":"boolean","default":true}},"required":["room","size"],"additionalProperties":false,"title":"ResizeRoom"}');
	expect("Result output", method("arch.resize_room").outputSchema.toString(),
		'{"type":"object","properties":{"name":{"type":"string"},"area":{"type":"integer"}},"required":["name","area"],"additionalProperties":false,"title":"Room"}');
	expect("no input", method("count").inputSchema.toString(),
		'{"type":"object","properties":{},"additionalProperties":false}');
	expect("output", method("count").outputSchema.toString(), '{"type":"integer"}');
	expect("parameters", method("add").inputSchema.toString(),
		'{"type":"object","properties":{"name":{"type":"string","description":"what to call it"},"width":{"type":"integer"},"height":{"anyOf":[{"type":"integer"},{"type":"null"}],"default":2},"owner":{"anyOf":[{"type":"string"},{"type":"null"}]}},"required":["name","width"],"additionalProperties":false}');
	expect("scalar input", method("find").inputSchema.toString(),
		'{"type":"object","properties":{"name":{"type":"string"}},"required":["name"],"additionalProperties":false}');
	expect("nothing output", method("remove").outputSchema.toString(), '{"type":"null"}');
	expect("Void output", method("clear").outputSchema.toString(), '{"type":"null"}');

	expect("enum error title", method("arch.resize_room").errorSchema?.field("title")?.asText() ?? "", "RoomError");
	expect("enum error", method("arch.resize_room").errorSchema?.field("oneOf")?.at(0)?.toString() ?? "",
		'{"type":"object","properties":{"Unknown":{"type":"array","prefixItems":[{"type":"string"}],"minItems":1,"maxItems":1}},"required":["Unknown"],"additionalProperties":false}');
	expect("String error", method("remove").errorSchema?.toString() ?? "", '{"type":"string"}');
	expect("no error", '${method("count").errorSchema == null}', "true");
	expect("opaque error", '${method("lock").errorSchema == null}', "true");
	expect("empty input", method("enter").inputSchema.toString(),
		'{"type":"object","properties":{},"additionalProperties":false,"title":"Nothing"}');

	// The implementation gets the caller's own value: no JSON on the way.
	final request = ResizeRoom("hall", Size(3, 4), null);
	expect("typed call", switch house.resize(request) {
		case Ok(room): '${room.name} ${room.area}';
		case Err(_): "error";
	}, "hall 12");
	expect("same call", call("arch.resize_room", '{"room":"hall","size":{"width":5,"height":4},"note":"n"}'),
		'{"name":"hall","area":20}');
	expect("decoded", '${house.received?.note} ${house.received?.snap} ${house.rooms.get("hall")}', "n true 20");
	expect("Err", call("arch.resize_room", '{"room":"attic","size":{"width":5,"height":4}}'),
		'error: Unknown(attic) {"Unknown":["attic"]}');
	expect("nullary Err", call("arch.resize_room", '{"room":"hall","size":{"width":0,"height":4}}'),
		'error: TooSmall {"TooSmall":[]}');

	// A malformed argument never reaches the method.
	final before = house.calls;
	expect("wrong type", call("arch.resize_room", '{"room":3,"size":{"width":5,"height":4}}'),
		"invalid: Invalid arguments: Expected JSON string");
	expect("missing", call("arch.resize_room", '{"size":{"width":5,"height":4}}'),
		'invalid: Missing required argument "room"');
	expect("nested missing", call("arch.resize_room", '{"room":"hall","size":{"width":5}}'),
		'invalid: Missing required argument "size.height"');
	expect("not an object", call("arch.resize_room", '[1]'), "invalid: Expected a JSON object of arguments");
	expect("no arguments, not an object", call("count", 'null'), "invalid: Expected a JSON object of arguments");
	expect("missing parameter", call("add", '{"name":"den"}'), 'invalid: Missing required argument "width"');
	expect("wrong parameter", call("add", '{"name":"den","width":"wide"}'),
		'invalid: Invalid argument "width": Expected JSON integer');
	expect("missing in a list", call("scale", '{"sizes":[{"width":1,"height":1},{"width":1}]}'),
		'invalid: Missing required argument "sizes[1].height"');
	expect("unknown", call("arch.resize_room", '{"room":"hall","size":{"width":5,"height":4},"snapp":true}'),
		'invalid: Unknown argument "snapp"');
	expect("nested unknown",
		call("arch.resize_room", '{"room":"hall","size":{"width":5,"height":4,"depth_m":1}}'),
		'invalid: Unknown argument "size.depth_m"');
	expect("unknown null", call("add", '{"name":"den","width":3,"Height":null}'),
		'invalid: Unknown argument "Height"');
	expect("unknown in a list", call("scale", '{"sizes":[{"width":1,"height":1},{"width":1,"height":1,"w":2}]}'),
		'invalid: Unknown argument "sizes[1].w"');
	expect("unknown without parameters", call("count", '{"all":true}'), 'invalid: Unknown argument "all"');
	expect("unknown in a map's record", call("tally", '{"counts":{},"sizes":{"any":{"width":1,"height":1,"w":2}}}'),
		'invalid: Unknown argument "sizes.any.w"');
	expect("not called", '${house.calls}', '$before');
	expect("map keys", call("tally", '{"counts":{"one":1,"two":2},"sizes":{"any":{"width":1,"height":1}}}'), "3");
	expect("Json.decode skips unknown", '${Json.decode<Size>('{"width":5,"height":4,"depth":1}').unwrap().width}', "5");

	expect("literal defaults", method("build").inputSchema.field("properties")?.toString() ?? "",
		'{"segments":{"anyOf":[{"type":"integer"},{"type":"null"}],"default":32},"label":{"anyOf":[{"type":"string"},{"type":"null"}],"default":"a \\"box\\"","description":"what it reads"},"enabled":{"anyOf":[{"type":"boolean"},{"type":"null"}],"default":false},"scale":{"anyOf":[{"type":"number"},{"type":"null"}],"default":1},"offset":{"anyOf":[{"type":"number"},{"type":"null"}],"default":-0.5},"serial":{"anyOf":[{"type":"integer"},{"type":"null"}],"default":4294967295},"parent":{"anyOf":[{"type":"string"},{"type":"null"}],"default":null}}');
	expect("literal defaults used", call("build", '{}'),
		'"32 a \\"box\\" false true -0.5 4294967295 null"');
	expect("abstract default", method("stretch").inputSchema.field("properties")?.toString() ?? "",
		'{"length":{"anyOf":[{"type":"number"},{"type":"null"}],"default":2.5}}');
	expect("abstract default used", call("stretch", '{}'), "2.5");
	expect("abstract default overridden", call("stretch", '{"length":4.5}'), "4.5");
	expect("abstract Err", call("stretch", '{"length":101}'), 'error: too long "too long"');
	// What `@:from` makes of the literal is not in the schema, but is the default.
	expect("abstract defaults", method("furnish").inputSchema.field("properties")?.toString() ?? "",
		'{"width":{"anyOf":[{"type":"number"},{"type":"null"}],"default":2},"depth":{"anyOf":[{"type":"number"},{"type":"null"}],"default":-1.5},"height":{"anyOf":[{"type":"number"},{"type":"null"}],"default":3.5},"title":{"anyOf":[{"type":"string"},{"type":"null"}],"default":"desk"},"price":{"anyOf":[{"type":"integer","description":"Its literals are converted, so none is the value."},{"type":"null"}]}}');
	expect("abstract defaults used", call("furnish", '{}'), '"true -1.5 3.5 desk 300"');
	expect("abstract defaults overridden",
		call("furnish", '{"width":7.5,"depth":1.5,"height":2.5,"title":"bed","price":5}'), '"false 1.5 2.5 bed 5"');

	expect("defaults", call("add", '{"name":"den","width":3}'), '{"name":"den","area":6}');
	expect("all parameters", call("add", '{"width":3,"height":5,"owner":"Ada","name":"den"}'),
		'{"name":"Ada\'s den","area":15}');
	expect("count", call("count", '{}'), "3");
	expect("null answer", call("find", '{"name":"attic"}'), "null");
	expect("record answer", call("find", '{"name":"den"}'), '{"name":"den","area":6}');
	expect("optional scale", call("scale", '{"sizes":[{"width":2,"height":3}]}'), "[6]");
	expect("scale", call("scale", '{"sizes":[{"width":2,"height":3}],"by":2}'), "[12]");
	expect("removed", call("remove", '{"name":"den"}'), "null");
	expect("String Err", call("remove", '{"name":"den"}'), 'error: no room den "no room den"');
	expect("cleared", call("clear", '{}') + ' ${house.count()}', "null 0");
	expect("JSON", call("echo", '{"value":{"a":[1,null]}}'), '{"a":[1,null]}');
	expect("opaque Err", call("lock", '{"door":0}'), "error: jammed -");
	expect("opaque Ok", call("lock", '{"door":3}'), "3");
	expect("empty record", call("enter", '{}'), "{}");
	expect("described", InvalidArgs("one").describe() + HandlerError("two").describe(), "onetwo");
	expect("exception", try call("crash", '{}') catch (error:Exception) 'thrown: ${error.message}',
		"thrown: the method's own");
	return failures == 0 ? 42 : 1;
}
