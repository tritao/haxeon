import std.bytes.Bytes;
import std.collections.ReadonlyArray;
import std.json.Json;
import std.rpc.ServiceDispatch;
import std.wire.JsonSchema;
import std.wire.JsonWire;
import std.wire.JsonWireWriter;
import std.wire.MessagePack;
import std.wire.MessagePackWriter;

// A field left out of a struct's wire form has its declared default, as a class's has, in every codec, schema and service. The
// exit code is the first check that failed, so that it runs where a program cannot print.

abstract Metres(Float) from Float to Float {
	inline function new(value:Float)
		this = value;

	public static inline function of(value:Float):Metres
		return new Metres(value);
}

enum Colour {
	Red;
	Green;
}

enum State {
	Idle;
	Ready(count:Int);
	Queued(ids:Array<Int>);
}

struct Copied {
	public final int:Int = 7;
	public final negative:Int = -3;
	public final large:Int64 = 5000000000;
	public final float:Float = 1.5;
	public final flag:Bool = true;
	public final text:String = "hi";
	public final nothing:Null<Int> = null;
	public final something:Null<Int> = 4;
	public final literalLength:Metres = 2.5;
	public final length:Metres = Metres.of(1.5);
	public final numbers:Array<Int> = [1, 2];
	public final negatives:Array<Float> = [-1.5, 2];
	public final colours:Array<Colour> = [Green];
	public final grid:Array<Array<Int>> = [[1], []];
	public final frozen:ReadonlyArray<Int> = [3, 4];
	public final maybe:Null<Array<String>> = ["x"];
	public final byName:Map<String, Int> = ["a" => 1, "b" => -2];
	public final lists:Map<String, Array<Int>> = ["a" => [1]];
	public final colour:Colour = Green;
	public final state:State = State.Ready(1);
	public final queued:Null<State> = Queued([5]);
}

class Shared {
	public final int:Int = 7;
	public final negative:Int = -3;
	public final large:Int64 = 5000000000;
	public final float:Float = 1.5;
	public final flag:Bool = true;
	public final text:String = "hi";
	public final nothing:Null<Int> = null;
	public final something:Null<Int> = 4;
	public final literalLength:Metres = 2.5;
	public final length:Metres = Metres.of(1.5);
	public final numbers:Array<Int> = [1, 2];
	public final negatives:Array<Float> = [-1.5, 2];
	public final colours:Array<Colour> = [Green];
	public final grid:Array<Array<Int>> = [[1], []];
	public final frozen:ReadonlyArray<Int> = [3, 4];
	public final maybe:Null<Array<String>> = ["x"];
	public final byName:Map<String, Int> = ["a" => 1, "b" => -2];
	public final lists:Map<String, Array<Int>> = ["a" => [1]];
	public final colour:Colour = Green;
	public final state:State = State.Ready(1);
	public final queued:Null<State> = Queued([5]);

	public function new() {}
}

@:wire struct Pinned {
	@:id(1) public final name:String;
	@:id(2) public final numbers:Array<Int> = [1, 2];
	@:id(3) public final state:State = Ready(2);
}

struct Outer {
	public final inner:Copied;
	public final all:Array<Copied> = [];
}

interface Service {
	function describe(settings:Copied, scale:Int):String;
	function append(settings:Copied):Array<Int>;
	function shared(settings:Shared):Shared;
	function copied(settings:Copied):Copied;
	function failing():Result<Void, Copied>;
	function failingShared():Result<Void, Shared>;
}

class Implementation implements Service {
	public function new() {}

	public function describe(settings:Copied, scale:Int):String
		return Json.encode(settings.numbers) + scale;

	public function append(settings:Copied):Array<Int> {
		settings.numbers.push(9);
		return settings.numbers;
	}

	public function shared(settings:Shared):Shared
		return settings;

	public function copied(settings:Copied):Copied
		return settings;

	public function failing():Result<Void, Copied>
		return Err(new Copied());

	public function failingShared():Result<Void, Shared>
		return Err(new Shared());
}

var failed = 0;

function expect(check:Int, passed:Bool):Void
	if (!passed && failed == 0)
		failed = check;

function emptyBytes():Bytes {
	final writer = MessagePackWriter();
	writer.writeMapHeader(0);
	return writer.getBytes();
}

function emptyText():String {
	final writer = JsonWireWriter();
	writer.writeObjectHeader(0);
	return writer.getString();
}

function checkValues(first:Int, value:Copied):Void {
	expect(first, value.int == 7 && value.negative == -3 && value.large == 5000000000 && value.float == 1.5);
	expect(first + 1, value.flag && value.text == "hi" && value.nothing == null && value.something == 4);
	expect(first + 2, (value.literalLength:Float) == 2.5 && (value.length:Float) == 1.5);
	expect(first + 3, value.numbers.length == 2 && value.numbers[0] == 1 && value.numbers[1] == 2);
	expect(first + 4, value.negatives.length == 2 && value.negatives[0] == -1.5 && value.negatives[1] == 2);
	expect(first + 5, value.colours.length == 1 && value.colours[0] == Green && value.colour == Green);
	expect(first + 6, value.grid.length == 2 && value.grid[0][0] == 1 && value.grid[1].length == 0);
	expect(first + 7, value.frozen.length == 2 && value.frozen[1] == 4);
	expect(first + 8, value.maybe != null && value.maybe[0] == "x");
	expect(first + 9, value.byName.size() == 2 && value.byName.get("a") == 1 && value.byName.get("b") == -2);
	expect(first + 10, value.state.match(Ready(1)));
	expect(first + 11, Json.encode(value) == Json.encode(new Copied()));
	expect(first + 12, Json.encode(value) == Json.encode(new Shared()));
}

/** What one decoded value does to its arrays and maps, no other sees. */
function checkFresh(check:Int, first:Copied, second:Copied):Void {
	first.numbers.push(3);
	first.grid[0].push(3);
	first.byName.set("c", 3);
	first.lists.get("a")?.push(3);
	first.maybe?.push("y");
	switch first.queued {
		case Queued(ids): ids.push(3);
		case _: expect(check, false);
	}
	expect(check, first.numbers.length == 3 && first.byName.size() == 3);
	expect(check + 1, Json.encode(second) == Json.encode(new Shared()));
}

function checkCodecs():Void {
	final json = () -> Json.decode<Copied>("{}").unwrap(),
		text = () -> JsonWire.decode<Copied>(emptyText()).unwrap(),
		bytes = () -> MessagePack.decode<Copied>(emptyBytes()).unwrap();
	checkValues(1, json());
	checkValues(21, text());
	checkValues(41, bytes());
	final shared = Json.encode(new Shared());
	expect(60, Json.encode(Json.decode<Shared>("{}").unwrap()) == shared);
	expect(61, Json.encode(JsonWire.decode<Shared>(emptyText()).unwrap()) == shared);
	expect(62, Json.encode(MessagePack.decode<Shared>(emptyBytes()).unwrap()) == shared);
	checkFresh(63, json(), json());
	checkFresh(65, text(), text());
	checkFresh(67, bytes(), bytes());
	// The default is for a missing field, not for an empty one.
	final given = Json.decode<Copied>('{"numbers":[],"byName":{},"maybe":null,"state":{"Idle":[]}}').unwrap();
	expect(69, given.numbers.length == 0 && given.byName.size() == 0 && given.maybe == null
		&& given.state.match(Idle) && given.frozen.length == 2);
}

function checkOthers():Void {
	final pinned = Json.decode<Pinned>('{"name":"a"}').unwrap();
	expect(70, pinned.numbers.length == 2 && pinned.state.match(Ready(2)));
	final writer = MessagePackWriter();
	writer.writeMapHeader(1);
	writer.writeInt(1);
	writer.writeString("a");
	expect(71, MessagePack.decode<Pinned>(writer.getBytes()).unwrap().numbers.length == 2);
	expect(72, Json.decode<Pinned>("{}").unwrap().name == "");
	final outer = Json.decode<Outer>('{"inner":{},"all":[{},{}]}').unwrap();
	expect(73, outer.inner.numbers.length == 2);
	outer.all[0].numbers.push(3);
	expect(74, outer.all[1].numbers.length == 2);
	expect(75, Json.decode<Outer>("{}").isErr());
}

function checkSchemas():Void {
	final copied = JsonSchema.of<Copied>(), shared = JsonSchema.of<Shared>();
	expect(80, copied.toString().replace('"title":"Copied"', '"title":"Shared"') == shared.toString());
	expect(81, copied.field("required") == null || copied.field("required")?.toString() == "[]");
	final properties = copied.field("properties");
	expect(82, properties?.field("negative")?.field("default")?.toString() == "-3");
	expect(83, properties?.field("literalLength")?.field("default")?.toString() == "2.5");
	expect(84, properties?.field("nothing")?.field("default")?.toString() == "null");
	expect(85, properties?.field("numbers")?.field("default") == null);
}

function checkService():Void {
	final methods = ServiceDispatch.of<Service>(new Implementation());
	function call(index:Int, input:String):String
		return switch methods[index].invokeJson(Json.parse(input).unwrap()) {
			case Ok(value): value.toString();
			case Err(InvalidArgs(message)): message;
			case Err(HandlerError(_, data)): "error " + (data?.toString() ?? "none");
		}
	expect(90, call(0, '{"settings":{},"scale":2}') == '"[1,2]2"');
	expect(91, call(1, "{}") == "[1,2,9]");
	expect(92, call(1, "{}") == "[1,2,9]");
	expect(93, call(2, "{}") == call(3, "{}"));
	expect(94, call(3, "{}") == Json.encode(new Copied()));
	expect(95, call(1, '{"numbers":[]}') == "[9]");
	expect(96, methods[2].inputSchema.toString().replace('"title":"Shared"', '"title":"Copied"')
		== methods[3].inputSchema.toString());
	// An error with such defaults has a codec, so its caller sees it.
	expect(97, methods[4].errorSchema != null
		&& methods[4].errorSchema?.toString()?.replace('"title":"Copied"', '"title":"Shared"')
		== methods[5].errorSchema?.toString());
	expect(98, call(4, "{}") == "error " + Json.encode(new Copied()));
	expect(99, call(5, "{}") == call(4, "{}"));
}

function main():Int {
	checkCodecs();
	checkOthers();
	checkSchemas();
	checkService();
	return failed == 0 ? 42 : failed;
}
