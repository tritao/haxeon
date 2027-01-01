import std.collections.ReadonlyArray;
import std.json.Json;
import std.rpc.ServiceDispatch;
import std.wire.JsonSchema;
import std.wire.JsonWire;
import std.wire.JsonWireWriter;
import std.wire.MessagePack;
import std.wire.MessagePackWriter;

// A ReadonlyArray<T> is on the wire what an Array<T> is, in every codec, schema and service. The exit code is the first check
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
	Path(points:ReadonlyArray<Point>, ?labels:ReadonlyArray<String>);
}

@:wire struct Mutable {
	@:id(1) @:minItems(1) @:maxItems(3) public final numbers:Array<Int>;
	@:id(2) public final points:Array<Point>;
	@:id(3) public final grid:Array<Array<Int>>;
	@:id(4) public final names:Null<Array<String>>;
	@:id(5) public final sparse:Array<Null<Int64>>;
	@:id(6) public final byName:Map<String, Array<Bool>>;
}

@:wire struct Frozen {
	@:id(1) @:minItems(1) @:maxItems(3) public final numbers:ReadonlyArray<Int>;
	@:id(2) public final points:ReadonlyArray<Point>;
	@:id(3) public final grid:ReadonlyArray<ReadonlyArray<Int>>;
	@:id(4) public final names:Null<ReadonlyArray<String>>;
	@:id(5) public final sparse:ReadonlyArray<Null<Int64>>;
	@:id(6) public final byName:Map<String, ReadonlyArray<Bool>>;
}

class Defaults {
	public final numbers:ReadonlyArray<Int> = [1, 2];
	public final colours:ReadonlyArray<Colour> = [Green];
	public final names:Null<ReadonlyArray<String>> = null;

	public function new() {}
}

interface Shapes {
	function sum(numbers:ReadonlyArray<Int>):Int;
	function reversed(@:minItems(1) @:maxItems(3) numbers:ReadonlyArray<Int>,
			@:maxItems(1) ?names:ReadonlyArray<String>):Result<ReadonlyArray<Int>, String>;
	function scaled(shape:Frozen):ReadonlyArray<Point>;
	function rejected():Result<Void, ReadonlyArray<String>>;
	function unusual():Result<Void, Defaults>;
}

class Implementation implements Shapes {
	public function new() {}

	public function sum(numbers:ReadonlyArray<Int>):Int
		return numbers.fold(0, (total, number) -> total + number);

	public function reversed(numbers:ReadonlyArray<Int>,
			?names:ReadonlyArray<String>):Result<ReadonlyArray<Int>, String> {
		if (names != null)
			return Err(names[0]);
		return Ok([for (index in 0...numbers.length) numbers[numbers.length - 1 - index]]);
	}

	public function scaled(shape:Frozen):ReadonlyArray<Point>
		return [for (point in shape.points) Point(point.x * 2, point.y * 2)];

	public function rejected():Result<Void, ReadonlyArray<String>>
		return Err(["a", "b"]);

	public function unusual():Result<Void, Defaults>
		return Err(Defaults());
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
	final numbers:ReadonlyArray<Int> = [3, 4];
	expect(20, Json.encode(numbers) == "[3,4]");
	expect(21, JsonWire.decode<ReadonlyArray<Int>>(JsonWire.encode(numbers)).unwrap()[1] == 4);
	expect(22, MessagePack.decode<ReadonlyArray<Int>>(MessagePack.encode(numbers)).unwrap()[0] == 3);
	expect(23, Json.decode<Null<ReadonlyArray<Int>>>("null").unwrap() == null);
	expect(24, Json.decode<ReadonlyArray<ReadonlyArray<Int>>>("[[1],[]]").unwrap()[1].isEmpty());
	switch Json.decode<Drawing>(Json.encode(Path([Point(1, 0.5)]))).unwrap() {
		case Path(points, labels):
			expect(25, points.length == 1 && points[0].y == 0.5 && labels == null);
	}
	switch MessagePack.decode<Drawing>(MessagePack.encode(Path([], ["a"]))).unwrap() {
		case Path(points, labels):
			expect(26, points.isEmpty() && labels != null && labels[0] == "a");
	}

	// Null is not an array.
	expect(27, Json.decode<ReadonlyArray<Int>>("null").isErr());
	expect(28, Json.decode<ReadonlyArray<ReadonlyArray<Int>>>("[null]").isErr());
	expect(29, Json.decode<Frozen>('{"numbers":null}').isErr());
	final nothing = MessagePackWriter();
	nothing.writeNil();
	expect(30, MessagePack.decode<ReadonlyArray<Int>>(nothing.getBytes()).isErr());
	expect(31, Json.decode<ReadonlyArray<Int>>('["a"]').isErr());

	// A missing array is empty, and a missing nullable one null; JsonWire requires the array.
	final empty = Json.decode<Frozen>("{}").unwrap();
	expect(32, empty.numbers.isEmpty() && empty.grid.isEmpty() && empty.names == null);
	final noFields = MessagePackWriter();
	noFields.writeMapHeader(0);
	expect(33, MessagePack.decode<Frozen>(noFields.getBytes()).unwrap().points.isEmpty());
	final noMembers = JsonWireWriter();
	noMembers.writeMapHeader(0);
	expect(34, JsonWire.decode<Frozen>(noMembers.getString()).isErr());

	final defaults = Json.decode<Defaults>("{}").unwrap();
	expect(35, defaults.numbers.length == 2 && defaults.numbers[1] == 2);
	expect(36, defaults.colours.length == 1 && defaults.colours[0] == Green && defaults.names == null);
}

function checkSchemas():Void {
	expect(40, JsonSchema.toJson<ReadonlyArray<Int>>() == '{"type":"array","items":{"type":"integer"}}');
	expect(41, JsonSchema.toJson<Null<ReadonlyArray<ReadonlyArray<String>>>>()
		== JsonSchema.toJson<Null<Array<Array<String>>>>());
	expect(42, JsonSchema.toJson<Frozen>().replace('"title":"Frozen"', '"title":"Mutable"')
		== JsonSchema.toJson<Mutable>());
	expect(43, JsonSchema.of<Frozen>().field("properties")?.field("numbers")?.toString()
		== '{"type":"array","items":{"type":"integer"},"minItems":1,"maxItems":3}');
}

function checkService():Void {
	final methods = ServiceDispatch.of<Shapes>(Implementation());
	function call(index:Int, input:String):String
		return switch methods[index].invokeJson(Json.parse(input).unwrap()) {
			case Ok(value): value.toString();
			case Err(InvalidArgs(message)): message;
			case Err(HandlerError(_, data)): "error " + (data?.toString() ?? "none");
		}
	expect(50, methods[1].inputSchema.toString()
		== '{"type":"object","properties":{"numbers":{"type":"array","items":{"type":"integer"},"minItems":1,"maxItems":3},"names":{"anyOf":[{"type":"array","items":{"type":"string"},"maxItems":1},{"type":"null"}]}},"required":["numbers"],"additionalProperties":false}');
	expect(51, methods[1].outputSchema.toString() == '{"type":"array","items":{"type":"integer"}}');
	expect(52, methods[3].errorSchema?.toString() == '{"type":"array","items":{"type":"string"}}');
	expect(53, call(0, '{"numbers":[1,2,3]}') == "6");
	expect(54, call(0, '{}') == 'Missing required argument "numbers"');
	expect(55, call(0, '{"numbers":null}') == 'Invalid argument "numbers": Expected JSON array');
	expect(56, call(1, '{"numbers":[1,2,3]}') == "[3,2,1]");
	expect(57, call(1, '{"numbers":[1],"names":["no"]}') == 'error "no"');
	expect(58, call(1, '{"numbers":[]}') == 'Invalid argument "numbers": must have at least 1 items');
	expect(59, call(1, '{"numbers":[1],"names":["a","b"]}') == 'Invalid argument "names": must have at most 1 items');
	final shape = '"grid":[[1]],"sparse":[null],"byName":{}';
	expect(60, call(2, '{"numbers":[1],"points":[{"x":2,"y":1.5}],$shape}') == '[{"x":4,"y":3}]');
	expect(61, call(2, '{"numbers":[1,2,3,4],"points":[],$shape}')
		== 'Invalid argument "numbers": must have at most 3 items');
	expect(62, call(2, '{"numbers":[1],"points":[{"x":2}],$shape}') == 'Missing required argument "points[0].y"');
	expect(63, call(3, '{}') == 'error ["a","b"]');
	// The default of `colours` names a constructor, which does not keep the error from having a codec.
	expect(64, methods[4].errorSchema != null);
	expect(65, call(4, '{}') == 'error {"numbers":[1,2],"colours":[{"Green":[]}],"names":null}');
}

function main():Int {
	checkCodecs(1, new Mutable([1, 2], [Point(1, 0.5)], [[1], [], [2, 3]], ["a"], [5000000000, null], ["k" => [true]]),
		new Frozen([1, 2], [Point(1, 0.5)], [[1], [], [2, 3]], ["a"], [5000000000, null], ["k" => [true]]));
	checkCodecs(10, new Mutable([], [], [], null, [], []), new Frozen([], [], [], null, [], []));
	checkRoots();
	checkSchemas();
	checkService();
	return failed == 0 ? 42 : failed;
}
