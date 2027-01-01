import std.json.Json;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;
import std.wire.JsonSchema;

// Constraint annotations are in the schemas of records and parameters, and ServiceDispatch refuses arguments outside them. The
// exit code is the first check that failed, so that it runs where a program cannot print.

abstract Metres(Float) from Float to Float {}

struct Point {
	@:min(-1.5) @:max(1.5) public final x:Float;
	@:name("up") @:max(9007199254740993) public final y:Int64;
}

struct Search {
	/** What to look for. */
	@:minLength(2) @:maxLength(4) @:pattern("^[a-z\\d]+$") public final words:String;
	@:minItems(1) @:maxItems(2) public final points:Array<Point>;
	@:min(1) public final limit:Null<Int>;
	public final target:Null<Target>;
	@:max(100) public final height:Metres = 1.0;
}

typedef Window = {
	@:min(0) var from:Int;
	@:optional @:maxLength(3) var label:String;
}

enum Target {
	At(point:Point, level:Int);
	Anywhere;
}

@:wire(tag = "kind") enum Shape {
	Named(name:String, spot:Null<Point>);
}

interface Finder {
	function search(request:Search):Int;
	function page(@:min(1) @:max(50) size:Int = 10, @:minLength(1) ?after:String, @:maxItems(2) tags:Array<String>):Int;
	function look(window:Window, shape:Null<Shape>):Int;
	function raise(@:min(0.5) @:max(9) height:Metres = 2.5):Metres;
}

class Implementation implements Finder {
	public var calls = 0;

	public function new() {}

	public function search(request:Search):Int {
		calls++;
		return request.points.length;
	}

	public function page(size:Int = 10, ?after:String, tags:Array<String>):Int {
		calls++;
		return size;
	}

	public function look(window:Window, shape:Null<Shape>):Int {
		calls++;
		return window.from;
	}

	public function raise(height:Metres = 2.5):Metres
		return height;
}

var failed = 0;

function expect(check:Int, passed:Bool):Void
	if (!passed && failed == 0)
		failed = check;

function main():Int {
	final finder = Implementation();
	final methods = ServiceDispatch.of<Finder>(finder);
	function call(index:Int, input:String):String
		return switch methods[index].invokeJson(Json.parse(input).unwrap()) {
			case Ok(value): value.toString();
			case Err(InvalidArgs(message)): message;
			case Err(HandlerError(_, _)): "handler";
		}

	final point =
		'{"type":"object","properties":{"x":{"type":"number","minimum":-1.5,"maximum":1.5},"up":{"type":"integer","maximum":9007199254740993}},"required":["x","up"],"additionalProperties":false,"title":"Point"}';
	expect(1, JsonSchema.toJson<Point>() == point);
	final search = JsonSchema.of<Search>().field("properties");
	expect(2,
		search?.field("words")?.toString()
		== '{"type":"string","minLength":2,"maxLength":4,"pattern":"^[a-z\\\\d]+$$","description":"What to look for."}');
	expect(3, search?.field("points")?.toString() == '{"type":"array","items":$point,"minItems":1,"maxItems":2}');
	expect(4, search?.field("limit")?.toString() == '{"anyOf":[{"type":"integer","minimum":1},{"type":"null"}]}');
	expect(5, search?.field("height")?.toString() == '{"type":"number","maximum":100,"default":1}');
	expect(6, JsonSchema.toJson<Window>()
		== '{"type":"object","properties":{"from":{"type":"integer","minimum":0},"label":{"anyOf":[{"type":"string","maxLength":3},{"type":"null"}]}},"required":["from"],"additionalProperties":false,"title":"Window"}');
	expect(7,
		methods[1].inputSchema.toString()
		== '{"type":"object","properties":{"size":{"anyOf":[{"type":"integer","minimum":1,"maximum":50},{"type":"null"}],"default":10},"after":{"anyOf":[{"type":"string","minLength":1},{"type":"null"}]},"tags":{"type":"array","items":{"type":"string"},"maxItems":2}},"required":["tags"],"additionalProperties":false}');

	final spot = '{"x":1.5,"up":2}';
	expect(10, call(0, '{"words":"ab1","points":[$spot]}') == "1");
	expect(11, call(0, '{"words":"ab1","points":[$spot,{"x":-1.5,"up":9007199254740993}],"limit":null}') == "2");
	finder.calls = 0;
	expect(12,
		call(0, '{"words":"a","points":[$spot]}') == 'Invalid argument "words": must have at least 2 characters');
	expect(13,
		call(0, '{"words":"abcde","points":[$spot]}') == 'Invalid argument "words": must have at most 4 characters');
	expect(14,
		call(0, '{"words":"AB","points":[$spot]}') == 'Invalid argument "words": must match the pattern ^[a-z\\d]+$$');
	expect(15, call(0, '{"words":"ab","points":[]}') == 'Invalid argument "points": must have at least 1 items');
	expect(16, call(0, '{"words":"ab","points":[$spot,$spot,$spot]}')
		== 'Invalid argument "points": must have at most 2 items');
	expect(17, call(0, '{"words":"ab","points":[$spot,{"x":1.6,"up":1}]}')
		== 'Invalid argument "points[1].x": must be at most 1.5');
	expect(18, call(0, '{"words":"ab","points":[{"x":-2,"up":1}]}')
		== 'Invalid argument "points[0].x": must be at least -1.5');
	// Integers compare exactly: these two are one Float.
	expect(19, call(0, '{"words":"ab","points":[{"x":0,"up":9007199254740994}]}')
		== 'Invalid argument "points[0].up": must be at most 9007199254740993');
	expect(20, call(0, '{"words":"ab","points":[$spot],"limit":0}') == 'Invalid argument "limit": must be at least 1');
	expect(21,
		call(0, '{"words":"ab","points":[$spot],"height":101}') == 'Invalid argument "height": must be at most 100');
	expect(22, call(0, '{"words":7,"points":[$spot]}') == "Invalid arguments: Expected JSON string");
	// A record in an enum's payload.
	expect(23, call(0, '{"words":"ab","points":[$spot],"target":{"At":[{"x":3,"up":1},1]}}')
		== 'Invalid argument "target.At[0].x": must be at most 1.5');
	expect(24, call(0, '{"words":"ab","points":[$spot],"target":{"At":[{"x":1},1]}}')
		== 'Missing required argument "target.At[0].up"');
	expect(47, call(0, '{"words":"ab","points":[$spot],"target":{"At":[{"x":1,"up":1,"down":1},1]}}')
		== 'Unknown argument "target.At[0].down"');
	expect(48, call(2, '{"window":{"from":3},"shape":{"name":"a","kind":"Named","spot":null,"size":1}}')
		== 'Unknown argument "shape.size"');
	expect(25, finder.calls == 0);
	expect(26, call(0, '{"words":"ab","points":[$spot],"target":{"At":[$spot,1]}}') == "1");
	expect(27, call(0, '{"words":"ab","points":[$spot],"target":{"Anywhere":[]}}') == "1");
	// Characters are code points, not UTF-16 units.
	expect(28, call(1, '{"after":"","tags":[]}') == 'Invalid argument "after": must have at least 1 characters');
	expect(29, call(2, '{"window":{"from":1,"label":"😀😀😀"}}') == "1");
	expect(30, call(2, '{"window":{"from":1,"label":"😀😀😀😀"}}')
		== 'Invalid argument "window.label": must have at most 3 characters');

	expect(40, call(1, '{"tags":[]}') == "10");
	expect(41, call(1, '{"size":50,"tags":["a","b"]}') == "50");
	expect(42, call(1, '{"size":51,"tags":[]}') == 'Invalid argument "size": must be at most 50');
	expect(43, call(1, '{"tags":["a","b","c"]}') == 'Invalid argument "tags": must have at most 2 items');
	expect(44, call(2, '{"window":{"from":-1}}') == 'Invalid argument "window.from": must be at least 0');
	expect(45, call(2, '{"window":{"from":3},"shape":{"name":"a","kind":"Named","spot":{"x":9,"up":1}}}')
		== 'Invalid argument "shape.spot.x": must be at most 1.5');
	expect(46, call(2, '{"window":{"from":3},"shape":{"name":"a","kind":"Named","spot":null}}') == "3");
	expect(49, methods[3].inputSchema.field("properties")?.toString()
		== '{"height":{"anyOf":[{"type":"number","minimum":0.5,"maximum":9},{"type":"null"}],"default":2.5}}');
	expect(50, call(3, '{}') == "2.5");
	expect(51, call(3, '{"height":7.5}') == "7.5");
	expect(52, call(3, '{"height":0.25}') == 'Invalid argument "height": must be at least 0.5');
	return failed == 0 ? 42 : failed;
}
