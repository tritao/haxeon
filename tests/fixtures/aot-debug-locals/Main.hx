// The program tests/integration/test-aot-debug-locals.sh debugs with gdb (ADR 0026): it stops at each line marked BP_... and
// reads locals and fields by their Haxe names. Some names are ones C or the generated code has a use for.

class Point {
	public var x:Int;
	public var y:Int;

	/** A C keyword, an object header's name, a macro of the C headers and one in capitals. */
	public var int:Int = 11;

	public var t:Int = 12;
	public var errno:Int = 13;
	public var NULL:Int = 14;
	public var _count:Int = 15;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}

	public function sum(scale:Int):Int {
		var total = (x + y) * scale;
		return total; // BP_METHOD
	}
}

class Labelled extends Point {
	public var label:String;

	public function new(label:String) {
		super(3, 4);
		this.label = label;
	}
}

function reassigned(start:Int):Int {
	var count = start + 1; // BP_FIRST
	count = count * 10; // BP_BEFORE
	count = count + 2; // BP_BETWEEN
	start = start + 100;
	return count + start; // BP_AFTER
}

function loop(limit:Int):Int {
	var acc = 0;
	for (i in 0...limit) {
		var square = i * i; // BP_LOOP
		acc = acc + square;
	}
	return acc; // BP_DONE
}

/** Locals named as the generated code names things. */
function awkward(seed:Int):Int {
	var v0 = seed + 1;
	var s1 = v0 + 1;
	var memcpy = s1 + 1;
	var hl_value = memcpy + 1;
	var register = hl_value + 1;
	// Locals of one name in sibling scopes, which C has no room for in one function, and `_`, which is not one to show.
	for (_ in 0...1) {
		var hl = seed + 5;
		seed = hl - 5;
	}
	for (_ in 0...1) {
		var hl = seed + 6;
		seed = hl - 6;
	}
	var total = v0 + s1 + memcpy + hl_value + register;
	return total; // BP_AWKWARD
}

function inspect(point:Labelled):Int {
	var other:Point = point;
	var name = point.label;
	return other.x + name.byteLength(); // BP_OBJECT
}

function main():Void {
	var point = new Labelled("probe");
	var total = reassigned(4) + loop(4) + awkward(20) + inspect(point) + point.sum(2);
	trace(total);
}
