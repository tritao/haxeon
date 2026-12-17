// A struct whose fields are set through setters taking a struct (docs/design/STRUCTS.md): the setter's call takes the
// scalar-argument ABI, which must not null-check its receiver, a struct, which is never null. A check kept the fresh
// value alive as an argument, so constructing it into a field allocated it on HashLink.

struct Axis {
	public final kind:Int;
	public final value:Float;

	public function new(kind:Int, value:Float) {
		this.kind = kind;
		this.value = value;
	}
}

/** Records which fields were set since construction, as UI styles do. */
@:nullSafety(Off)
struct Style {
	public var width(default, set):Axis;
	public var gap(default, set):Float;
	public var assigned(default, null):Int;

	public function new() {
		width = new Axis(0, 0.0);
		gap = 0.0;
		assigned = 0;
	}

	inline function set_width(value:Axis):Axis {
		assigned |= 1;
		return width = value;
	}

	inline function set_gap(value:Float):Float {
		assigned |= 2;
		return gap = value;
	}
}

class Holder {
	public var style = new Style();

	public function new() {}
}

var holder = new Holder();

@:noInline function construct(kind:Int):Void {
	var style = new Style();
	style.width = new Axis(kind, 2.5);
	holder.style = style;
}

function main():Int {
	construct(1);
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	#end
	for (kind in 0...64)
		construct(kind);
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before)
		return 10;
	#end
	var style = holder.style;
	if (style.width.kind != 63 || style.width.value != 2.5 || style.gap != 0.0 || style.assigned != 1)
		return 1;
	return 42;
}
