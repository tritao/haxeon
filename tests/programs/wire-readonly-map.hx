import std.collections.ReadonlyArray;
import std.collections.ReadonlyMap;
import std.json.Json;
import std.rpc.ServiceDispatch;
import std.wire.JsonSchema;
import std.wire.JsonWire;
import std.wire.MessagePack;
import std.wire.MessagePackWriter;

// A ReadonlyMap<K, V> is on the wire what a Map<K, V> is, in every codec, schema and service. The exit code is the first check
// that failed, so that it runs where a program cannot print.

struct Point {
	public final x:Int;
	public final y:Float;
}

enum Colour {
	Red;
	Green;
}

enum Drawing {
	Named(points:ReadonlyMap<String, Point>, ?labels:ReadonlyMap<Int, String>);
}

@:wire struct Mutable {
	@:id(1) public final counts:Map<String, Int>;
	@:id(2) public final points:Map<Int, Point>;
	@:id(3) public final nested:Map<String, Map<Int, Bool>>;
	@:id(4) public final names:Null<Map<String, String>>;
	@:id(5) public final colours:Map<Colour, Null<Int64>>;
	@:id(6) public final lists:Array<Map<String, Array<Int>>>;
}

@:wire struct Frozen {
	@:id(1) public final counts:ReadonlyMap<String, Int>;
	@:id(2) public final points:ReadonlyMap<Int, Point>;
	@:id(3) public final nested:ReadonlyMap<String, ReadonlyMap<Int, Bool>>;
	@:id(4) public final names:Null<ReadonlyMap<String, String>>;
	@:id(5) public final colours:ReadonlyMap<Colour, Null<Int64>>;
	@:id(6) public final lists:ReadonlyArray<ReadonlyMap<String, ReadonlyArray<Int>>>;
}

class Defaults {
	public final counts:ReadonlyMap<String, Int> = ["a" => 1, "b" => -2];
	public final colours:ReadonlyMap<String, Colour> = ["go" => Green];
	public final names:Null<ReadonlyMap<String, String>> = null;

	public function new() {}
}

interface Tallies {
	function sum(counts:ReadonlyMap<String, Int>):Int;
	function doubled(counts:ReadonlyMap<String, Int>,
			?names:ReadonlyMap<String, String>):Result<ReadonlyMap<String, Int>, String>;
	function rejected():Result<Void, ReadonlyMap<String, Int>>;
	function unusual():Result<Void, Defaults>;
}

class Implementation implements Tallies {
	public function new() {}

	public function sum(counts:ReadonlyMap<String, Int>):Int {
		var total = 0;
		for (count in counts)
			total += count;
		return total;
	}

	public function doubled(counts:ReadonlyMap<String, Int>,
			?names:ReadonlyMap<String, String>):Result<ReadonlyMap<String, Int>, String> {
		if (names != null)
			return Err(names["who"] ?? "nobody");
		return Ok([for (name => count in counts) name => count * 2]);
	}

	public function rejected():Result<Void, ReadonlyMap<String, Int>>
		return Err(["left" => 3]);

	public function unusual():Result<Void, Defaults>
		return Err(new Defaults());
}

var failed = 0;

function expect(check:Int, passed:Bool):Void
	if (!passed && failed == 0)
		failed = check;

function checkCodecs(first:Int, mutable:Mutable, frozen:Frozen):Void {
	final json = Json.encode(mutable), text = JsonWire.encode(mutable), bytes = MessagePack.encode(mutable);
	expect(first, Json.encode(frozen) == json);
	expect(first + 1, JsonWire.encode(frozen) == text);
	expect(first + 2, MessagePack.encode(frozen).compare(bytes) == 0);
	expect(first + 3, Json.encode(Json.decode<Frozen>(json).unwrap()) == json);
	expect(first + 4, Json.encode(JsonWire.decode<Frozen>(text).unwrap()) == json);
	expect(first + 5, Json.encode(MessagePack.decode<Frozen>(bytes).unwrap()) == json);
}

function checkRoots():Void {
	final counts:ReadonlyMap<String, Int> = ["a" => 3];
	expect(20, Json.encode(counts) == '{"a":3}');
	expect(21, JsonWire.decode<ReadonlyMap<String, Int>>(JsonWire.encode(counts)).unwrap()["a"] == 3);
	expect(22, MessagePack.decode<ReadonlyMap<String, Int>>(MessagePack.encode(counts)).unwrap()["a"] == 3);
	expect(23, Json.decode<Null<ReadonlyMap<String, Int>>>("null").unwrap() == null);
	switch Json.decode<Drawing>(Json.encode(Named(["p" => Point(1, 0.5)]))).unwrap() {
		case Named(points, labels):
			expect(24, points.size() == 1 && points["p"]?.y == 0.5 && labels == null);
	}
	switch MessagePack.decode<Drawing>(MessagePack.encode(Named([], [7 => "a"]))).unwrap() {
		case Named(points, labels):
			expect(25, points.isEmpty() && labels != null && labels[7] == "a");
	}

	// Null is not a map.
	expect(26, Json.decode<ReadonlyMap<String, Int>>("null").isErr());
	expect(27, Json.decode<Frozen>('{"counts":null}').isErr());
	expect(28, Json.decode<ReadonlyMap<String, Int>>('{"a":"b"}').isErr());
	final nothing = MessagePackWriter();
	nothing.writeNil();
	expect(29, MessagePack.decode<ReadonlyMap<String, Int>>(nothing.getBytes()).isErr());

	// A missing map is empty, and a missing nullable one null.
	final empty = Json.decode<Frozen>("{}").unwrap();
	expect(30, empty.counts.isEmpty() && empty.nested.isEmpty() && empty.names == null);
	final noFields = MessagePackWriter();
	noFields.writeMapHeader(0);
	expect(31, MessagePack.decode<Frozen>(noFields.getBytes()).unwrap().points.isEmpty());

	final defaults = Json.decode<Defaults>("{}").unwrap();
	expect(32, defaults.counts.size() == 2 && defaults.counts["b"] == -2);
	expect(33, defaults.colours["go"] == Green && defaults.names == null);
}

function checkSchemas():Void {
	expect(40, JsonSchema.toJson<ReadonlyMap<String, Int>>() == JsonSchema.toJson<Map<String, Int>>());
	expect(41, JsonSchema.toJson<ReadonlyMap<String, Int>>()
		== '{"type":"object","additionalProperties":{"type":"integer"}}');
	expect(42, JsonSchema.toJson<Null<ReadonlyMap<Colour, ReadonlyMap<Int, String>>>>()
		== JsonSchema.toJson<Null<Map<Colour, Map<Int, String>>>>());
	expect(43, JsonSchema.toJson<Frozen>().replace('"title":"Frozen"', '"title":"Mutable"')
		== JsonSchema.toJson<Mutable>());
}

function checkService():Void {
	final methods = ServiceDispatch.of<Tallies>(new Implementation());
	function call(index:Int, input:String):String
		return switch methods[index].invokeJson(Json.parse(input).unwrap()) {
			case Ok(value): value.toString();
			case Err(InvalidArgs(message)): message;
			case Err(HandlerError(_, data)): "error " + (data?.toString() ?? "none");
		}
	final counts = '{"type":"object","additionalProperties":{"type":"integer"}}';
	expect(50, methods[0].inputSchema.toString()
		== '{"type":"object","properties":{"counts":$counts},"required":["counts"],"additionalProperties":false}');
	expect(51, methods[1].outputSchema.toString() == counts);
	expect(52, methods[2].errorSchema?.toString() == counts);
	expect(53, call(0, '{"counts":{"a":1,"b":2}}') == "3");
	expect(54, call(0, '{}') == 'Missing required argument "counts"');
	expect(55, call(0, '{"counts":null}') == 'Invalid argument "counts": Expected JSON object for map');
	expect(56, call(1, '{"counts":{"a":4}}') == '{"a":8}');
	expect(57, call(1, '{"counts":{},"names":{"who":"no"}}') == 'error "no"');
	expect(58, call(2, '{}') == 'error {"left":3}');
	expect(59, methods[3].errorSchema != null);
	expect(60, call(3, '{}') == 'error {"counts":{"a":1,"b":-2},"colours":{"go":{"Green":[]}},"names":null}');
}

function main():Int {
	checkCodecs(1,
		new Mutable(["b" => 1, "a" => 2], [3 => Point(1, 0.5)], ["n" => [1 => true], "e" => []], ["k" => "v"],
		[Green => 5000000000, Red => null], [["x" => [1, 2]], []]),
		new Frozen(["b" => 1, "a" => 2], [3 => Point(1, 0.5)], ["n" => [1 => true], "e" => []], ["k" => "v"],
		[Green => 5000000000, Red => null], [["x" => [1, 2]], []]));
	checkCodecs(10, new Mutable([], [], [], null, [], []), new Frozen([], [], [], null, [], []));
	checkRoots();
	checkSchemas();
	checkService();
	return failed == 0 ? 42 : failed;
}
