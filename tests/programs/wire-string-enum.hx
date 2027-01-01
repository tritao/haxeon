import std.json.Json;
import std.toml.Toml;
import std.wire.JsonSchema;
import std.wire.JsonWire;
import std.wire.MessagePack;
import std.wire.MessagePackReader;
import std.wire.WireError;

// `@:wire(string)` writes a nullary enum as its constructors' names, in every format and as map keys, and a record without
// fields is an empty object. The exit code is the first check that failed, so that it runs where a program cannot print.

/** Where to go. */
@:wire(string)
enum Direction {
	/** Up on the map. */
	North;

	@:name("south") South;
	@:rename("the east") East;
}

/** Nothing to say. */
struct Nothing {}

class Blank {
	public function new() {}
}

class Turn {
	public var to:Direction = South;

	public function new() {}
}

typedef Hollow = {}

struct Route {
	public final first:Direction;
	public final last:Null<Direction>;
	public final stops:Array<Direction>;
	public final lengths:Map<Direction, Int>;
	public final nothing:Nothing;
	public final blank:Null<Blank>;
}

var failed = 0;

function expect(check:Int, passed:Bool):Void
	if (!passed && failed == 0)
		failed = check;

function malformed<T>(result:Result<T, WireError>):Bool
	return switch result {
		case Err(Malformed(_)): true;
		case _: false;
	}

/** Whether `route` is the one `main` writes. */
function isWhole(route:Route):Bool
	return route.first == North && route.last == East && route.stops.length == 2 && route.stops[0] == South
		&& route.stops[1] == North && route.lengths.get(South) == 5 && route.lengths.get(East) == 7
		&& route.blank != null;

function checkEnum():Void {
	expect(1, Json.encode(North) == '"North"');
	expect(2, Json.encode([South, East]) == '["south","the east"]');
	expect(3, Json.decode<Direction>('"south"').unwrap() == South);
	expect(4, malformed(Json.decode<Direction>('"South"')));
	expect(5, malformed(Json.decode<Direction>('{"North":[]}')));
	expect(6, malformed(Json.decode<Direction>('1')));
	expect(7, JsonWire.encode(East) == '{"version":1,"value":"the east"}');
	expect(8, JsonWire.decode<Direction>(JsonWire.encode(East)).unwrap() == East);
	expect(9, malformed(JsonWire.decode<Direction>('{"version":1,"value":"West"}')));
	final packed = MessagePack.encode(South);
	expect(10, MessagePackReader(packed).readString() == "south");
	expect(11, MessagePack.decode<Direction>(packed).unwrap() == South);
	expect(12, malformed(MessagePack.decode<Direction>(MessagePack.encode("West"))));
	expect(13, malformed(MessagePack.decode<Direction>(MessagePack.encode(1))));

	final keyed:Map<Direction, Int> = [South => 2, North => 1];
	expect(14, Json.encode(keyed) == '{"North":1,"south":2}');
	expect(15, Json.decode<Map<Direction, Int>>('{"the east":3}').unwrap().get(East) == 3);
	expect(16, malformed(Json.decode<Map<Direction, Int>>('{"West":3}')));
	expect(17, JsonWire.decode<Map<Direction, Int>>(JsonWire.encode(keyed)).unwrap().get(South) == 2);
	expect(18, MessagePack.decode<Map<Direction, Int>>(MessagePack.encode(keyed)).unwrap().get(North) == 1);

	expect(19, JsonSchema.toJson<Direction>()
		== '{"type":"string","enum":["North","south","the east"],"title":"Direction","description":"Where to go."}');
	expect(20,
		JsonSchema.toJson<Map<Direction, Bool>>()
		== '{"type":"object","propertyNames":{"enum":["North","south","the east"]},"additionalProperties":{"type":"boolean"}}');
}

function checkEmpty():Void {
	expect(30, Json.encode(Nothing()) == "{}");
	expect(31, Json.encode(new Blank()) == "{}");
	expect(32, Json.decode<Nothing>("{}").isOk());
	expect(33, Json.decode<Nothing>('{"later":{"a":[1]},"b":null}').isOk());
	expect(34, malformed(Json.decode<Nothing>("[]")));
	expect(35, malformed(Json.decode<Blank>("null")));
	expect(36, malformed(Json.decode<Blank>('"text"')));
	expect(37, JsonWire.encode(Nothing()) == '{"version":1,"value":{}}');
	expect(38, JsonWire.decode<Blank>('{"version":1,"value":{"later":1}}').isOk());
	expect(39, malformed(JsonWire.decode<Blank>('{"version":1,"value":[]}')));
	final packed = MessagePack.encode(Nothing());
	expect(40, packed.length == 1 && packed.get(0) == 0x80);
	expect(41, MessagePack.decode<Nothing>(packed).isOk());
	expect(43, MessagePack.decode<Blank>(MessagePack.encode(["later" => 1])).isOk());
	expect(44, malformed(MessagePack.decode<Blank>(MessagePack.encode([1]))));
	expect(45, JsonSchema.toJson<Nothing>()
		== '{"type":"object","properties":{},"additionalProperties":false,"title":"Nothing","description":"Nothing to say."}');
	expect(46, JsonSchema.toJson<Blank>()
		== '{"type":"object","properties":{},"additionalProperties":false,"title":"Blank"}');
	expect(47, Json.encode([Nothing(), Nothing()]) == "[{},{}]");
	expect(48, Json.decode<Array<Nothing>>("[{},{}]").unwrap().length == 2);
	final hollow:Hollow = {};
	expect(49, Json.encode(hollow) == "{}");
	expect(50, Json.decode<Hollow>('{"a":1}').isOk());
	expect(51, malformed(Json.decode<Hollow>("3")));
}

function checkRecord():Void {
	final route = Route(North, East, [South, North], [South => 5, East => 7], Nothing(), new Blank());
	final text = Json.encode(route);
	expect(60,
		text
		== '{"first":"North","last":"the east","stops":["south","North"],"lengths":{"south":5,"the east":7},"nothing":{},"blank":{}}');
	expect(61, isWhole(Json.decode<Route>(text).unwrap()));
	expect(62, isWhole(JsonWire.decode<Route>(JsonWire.encode(route)).unwrap()));
	expect(63, isWhole(MessagePack.decode<Route>(MessagePack.encode(route)).unwrap()));
	final sparse = Json.decode<Route>('{"first":"south","nothing":{}}').unwrap();
	expect(64, sparse.first == South && sparse.last == null && sparse.blank == null);
	expect(65, malformed(Json.decode<Route>('{"first":"south"}')));
	expect(66, malformed(Json.decode<Route>('{"nothing":{}}')));
	expect(68,
		Json.decode<Turn>("{}").unwrap().to == South && Json.decode<Turn>('{"to":"North"}').unwrap().to == North);
	final read = Toml.decode<Route>('first = "the east"\nstops = ["North"]\n[nothing]\n').unwrap();
	expect(67, read.first == East && read.stops[0] == North);
}

function main():Int {
	checkEnum();
	checkEmpty();
	checkRecord();
	return failed == 0 ? 42 : failed;
}
