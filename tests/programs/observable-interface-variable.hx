import std.reactive.Effect;
import std.reactive.ReactiveRuntime;

interface Counted {
	var count:Int;
}

class CountedModel implements Observable implements Counted {
	public var count:Int = 1;

	public function new() {}
}

// A variable of an observable class read and written through an interface it implements is tracked as one read and written on
// the class: the effect reading it runs again after a write through the interface.
function main():Int {
	var model = new CountedModel();
	var counted:Counted = model;
	var runs = 0, seen = 0;
	var effect = new Effect(() -> {
		runs++;
		seen = counted.count;
	});
	ReactiveRuntime.flushEffects();
	if (runs != 1 || seen != 1)
		return 1;
	counted.count = 5;
	ReactiveRuntime.flushEffects();
	effect.dispose();
	if (runs != 2 || seen != 5)
		return 2 + runs * 10;
	return 42;
}
