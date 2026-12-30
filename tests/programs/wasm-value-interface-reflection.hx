import runtime.DynamicAccess;

interface Readable {
	function read():Int;
}

class Owner {
	public function new() {}
}

struct Value implements Readable {
	public var x:Int;
	public var owner:Owner;
	public function new(x:Int, owner:Owner) {
		this.x = x;
		this.owner = owner;
	}
	public function read():Int return x;
	public function advance():Int {
		x++;
		return x;
	}
	public function twice():Int return x * 2;
}

function makeAdvance():Dynamic {
	var owner = new Owner(), value:Dynamic = new Value(10, owner);
	return value.advance;
}

function main():Int {
	var owner = new Owner();
	var raw:Dynamic = new Value(3, owner);
	if (raw.x != 3 || raw.read() != 3 || raw.twice() != 6) return 1;
	raw.x = 5;
	if (raw.x != 5 || raw.owner != owner) return 2;
	var boxed:Readable = cast raw;
	var view:Dynamic = boxed;
	if (view.x != 5 || view.read() != 5 || view.twice() != 10) return 3;
	if (DynamicAccess.hasField(view, "value") || !DynamicAccess.hasField(view, "x")) return 4;
	view.x = 7;
	if (boxed.read() != 7 || raw.x != 5 || view.owner != owner) return 5;
	var advance:Dynamic = raw.advance;
	collectFully();
	if (advance() != 6 || raw.x != 6 || boxed.read() != 7) return 6;
	var retained:Dynamic = makeAdvance();
	collectFully();
	if (retained() != 11 || retained() != 12) return 7;
	return 42;
}

/** Collects everything, where a program can ask its collector to: Wasm GC's engine collects when it decides. */
function collectFully():Void {
	#if !wasmgc
	std.memory.Collector.collectFully();
	#end
}
