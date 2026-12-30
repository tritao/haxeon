import std.process.Environment;

/**
 * A cast from Dynamic to a class has a fast path for null and for a value of exactly that class, and calls the runtime
 * for the rest. A class's `__cast` can answer that call with another object, which the cast must give: the fast path's
 * own store once landed on the join of both paths, the call's result was dropped, and the value went on as the object it
 * was cast from. Stock Haxe's standard library meets it in every `Array<Dynamic>` read of a typed array
 * (`haxe.Json.stringify` of an object with an array field).
 */
class Source {
	public var length:Int;

	public function new(length:Int)
		this.length = length;

	function __cast(to:Dynamic):Dynamic
		return new View(this);
}

class View {
	public var source:Source;

	public function new(source:Source)
		this.source = source;

	public function size():Int
		return source.length;
}

class JitDynamicCastEdgeMain {
	static function fail(message:String):Void {
		println("FAIL: " + message);
		Environment.exit(1);
	}

	@:nullSafety(Off)
	static function sizeOf(value:Dynamic):Int {
		var view:View = value;
		return view == null ? -1 : view.size();
	}

	static function main():Void {
		for (round in 0...100) {
			if (sizeOf(new Source(round)) != round)
				fail("a Source cast to View through __cast did not give the View");
			if (sizeOf(new View(new Source(round + 1))) != round + 1)
				fail("a View cast to View changed");
			if (sizeOf(null) != -1)
				fail("null cast to View was not null");
		}
		println("PASS: a cast from Dynamic gives what __cast returns");
	}
}
