// A struct holding a nested struct and an optional struct, built with branches into a local and then converted to an
// interface, is built in its interface box: the local costs no more than constructing in place.
interface Described {
	function weight():Int;
}

struct Spacing implements Equatable {
	public var left:Float;
	public var right:Float;
	public var gap:Float;
	public function new() {
		left = 0.0;
		right = 0.0;
		gap = 0.0;
	}
}

struct Callback implements Equatable {
	public final id:Int;
	public function new(id:Int) this.id = id;
	public function equals(other:Callback):Bool return true;
}

struct Widget implements Described {
	public final label:String;
	public final spacing:Spacing;
	public final onPress:Null<Callback>;
	public final selected:Bool;
	public function new(label:String, ?spacing:Spacing, ?press:Int, ?selected:Bool) {
		this.label = label;
		this.spacing = spacing == null ? new Spacing() : spacing;
		if (this.spacing.gap == 0.0) this.spacing.gap = 8.0;
		onPress = press == null ? null : new Callback(press);
		this.selected = selected == true;
	}
	public function weight():Int {
		var pressed = onPress;
		return label.byteLength() + Math.trunc(spacing.gap) + (pressed == null ? 0 : pressed.id) + (selected ? 100 : 0);
	}
}

class Holder {
	public var views:Array<Described> = [];
	public function new() {}
}

function viaLocal(holder:Holder, label:String, press:Null<Int>, selected:Bool):Void {
	var spacing = new Spacing();
	spacing.left = 4.0;
	var item = new Widget(label, spacing, press, selected);
	holder.views.push(item);
}

function direct(holder:Holder, label:String, press:Null<Int>, selected:Bool):Void
	holder.views.push(new Widget(label, null, press, selected));

function main():Int {
	var holder = new Holder();
	viaLocal(holder, "abc", 5, true);
	viaLocal(holder, "de", null, false);
	direct(holder, "f", 2, false);
	if (holder.views[0].weight() != 3 + 8 + 5 + 100) return 1;
	if (holder.views[1].weight() != 2 + 8) return 2;
	if (holder.views[2].weight() != 1 + 8 + 2) return 3;
	#if !wasm
	var local = new Holder(), inPlace = new Holder();
	for (_ in 0...64) {
		viaLocal(local, "w", 1, false);
		direct(inPlace, "w", 1, false);
	}
	local.views = [];
	inPlace.views = [];
	var before = std.memory.Collector.allocatedBytes();
	for (_ in 0...32) viaLocal(local, "w", 1, false);
	var localBytes = std.memory.Collector.allocatedBytes() - before;
	before = std.memory.Collector.allocatedBytes();
	for (_ in 0...32) direct(inPlace, "w", 1, false);
	var directBytes = std.memory.Collector.allocatedBytes() - before;
	if (localBytes != directBytes) return 4;
	#end
	return 42;
}
