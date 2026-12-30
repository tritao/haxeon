// How long the standard library's JSON encoders take (README.md): nanoseconds a call, the fastest of several batches.
import std.json.Json;
import std.json.JsonValue;
import std.time.Instant;

struct Greeting {
	public final message:String;
	public final name:String;
	public final id:String;
}

struct Item {
	public final id:Int;
	public final title:String;
	public final price:Float;
	public final stocked:Bool;
	public final note:Null<String>;
	public final sizes:Array<Int>;
}

struct Order {
	public final customer:String;
	public final items:Array<Item>;
	public final counts:Map<String, Int>;
}

/** Keeps the encoders' results from being unused. */
var checked = 0;

function measure(name:String, encode:() -> String):Void {
	final text = encode();
	var calls = 1, best = Math.POSITIVE_INFINITY;
	function batch():Float {
		final start = Instant.now();
		for (_ in 0...calls)
			checked += encode().byteLength();
		return start.elapsed();
	}
	while (batch() < 0.01)
		calls *= 2;
	for (_ in 0...25)
		best = best.min(batch() / calls);
	println('$name,${text.byteLength()},${(best * 1e9).round().toInt()}');
}

function order(size:Int):Order
	return new Order("Ana Ribeiro", [
		for (index in 0...size)
			new Item(index * 1000, 'item number $index', index * 1.25, index % 2 == 0,
			index % 3 == 0 ? null : "in the back",
			[index, -index, 100000 + index])
	], [
		"open" => 3,
		"closed" => 1200
	]);

function main():Void {
	final greeting = new Greeting("Hello, World!", "haxeon", "req-12345");
	measure("greeting", () -> Json.encode(greeting));
	final small = order(2), large = order(200);
	measure("order of 2", () -> Json.encode(small));
	measure("order of 200", () -> Json.encode(large));
	final numbers = [for (index in 0...1000) index * 7919 - 3000000];
	measure("1000 integers", () -> Json.encode(numbers));
	final floats = [for (index in 0...1000) index / 7];
	measure("1000 floats", () -> Json.encode(floats));
	final plain =
		[for (_ in 0...20) "The quick brown fox jumps over the lazy dog and keeps running until it is dark. "];
	measure("20 plain texts", () -> Json.encode(plain));
	final escaped = [for (_ in 0...20) "a \"quoted\" path C:\\temp\\file\nwith\ttabs and a \x01 control"];
	measure("20 escaped texts", () -> Json.encode(escaped));
	final accents = [for (_ in 0...20) "Olá, São João: 東京 is not ASCII, nor is 😀 at the end"];
	measure("20 Unicode texts", () -> Json.encode(accents));
	final value = Json.parse(Json.encode(large)).unwrap();
	measure("print order of 200", () -> Json.print(value));
	measure("print it indented", () -> Json.print(value, "  "));
	final dynamics:Dynamic = haxe.Json.parse(Json.encode(large));
	measure("haxe.Json order of 200", () -> haxe.Json.stringify(dynamics));
	measure("haxe.Json indented", () -> haxe.Json.stringify(dynamics, null, "  "));
	if (checked == 0)
		throw new Exception("nothing was encoded");
}
