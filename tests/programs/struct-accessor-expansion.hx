// A struct's `inline` accessors are copied into their callers before the value passes decide how a value is passed, so a
// setter is the field writes it is made of (docs/design/STRUCTS.md): a struct built, returned or laid over another through
// its setters allocates nothing on HashLink. Each accessor must still mean what its call did: what a setter returns, a
// getter's read, the order of writes, a copy staying apart from what it was copied from.

struct Pair {
	public final a:Float;
	public final b:Float;

	public function new(a:Float, b:Float) {
		this.a = a;
		this.b = b;
	}
}

/** Records which fields were set, as UI styles do; large and branchy enough that its methods are not inlined. */
@:nullSafety(Off)
struct Style {
	public var x(default, set):Float;
	public var y(default, set):Float;
	public var pair(default, set):Pair;
	public var assigned(default, null):Int;
	public var area(get, never):Float;

	public function new() {
		x = 0.0;
		y = 0.0;
		pair = new Pair(0.0, 0.0);
		assigned = 0;
	}

	inline function set_x(value:Float):Float {
		assigned |= 1;
		return x = value;
	}

	inline function set_y(value:Float):Float {
		assigned |= 2;
		return y = value;
	}

	inline function set_pair(value:Pair):Pair {
		assigned |= 4;
		return pair = value;
	}

	inline function get_area():Float
		return x * y;

	/** This style with the fields `other` assigned laid over it. */
	public function overriddenBy(other:Style):Style {
		var result = this;
		if (other.assigned & 1 != 0)
			result.x = other.x;
		if (other.assigned & 2 != 0)
			result.y = other.y;
		if (other.assigned & 4 != 0)
			result.pair = other.pair;
		return result;
	}
}

class Holder {
	public var style = new Style();

	public function new() {}
}

var holder = new Holder();
var given = makeGiven();

function makeGiven():Style {
	var style = new Style();
	style.y = 3.0;
	return style;
}

/** A fresh style through setters, its setter's result used, returned. */
@:noInline function make(k:Float):Style {
	var style = new Style();
	var set = style.x = k;
	style.pair = new Pair(set, k + 1.0);
	return style;
}

@:noInline function rebuild(k:Float):Void
	holder.style = make(k).overriddenBy(given);

@:noInline function layOver():Void
	holder.style = holder.style.overriddenBy(given);

function main():Int {
	rebuild(1.0);
	layOver();
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	#end
	for (index in 0...64) {
		rebuild(index);
		layOver();
	}
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before)
		return 10;
	#end
	var style = holder.style;
	if (style.x != 63.0 || style.y != 3.0 || style.pair.a != 63.0 || style.pair.b != 64.0 || style.assigned != 7)
		return 1;
	if (style.area != 189.0)
		return 2;
	// A copy stays apart from what it was copied from, through setters on either.
	var copy = style;
	copy.x = 5.0;
	style.y = 7.0;
	if (copy.x != 5.0 || copy.y != 3.0 || style.x != 63.0 || style.y != 7.0)
		return 3;
	// A setter's result is the value assigned.
	var fresh = new Style();
	if ((fresh.y = 4.5) != 4.5 || fresh.assigned != 2)
		return 4;
	return 42;
}
