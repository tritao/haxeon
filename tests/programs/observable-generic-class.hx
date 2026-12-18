import std.reactive.Effect;
import std.reactive.ReactiveRuntime;

class Chosen<T> implements Observable {
	public var value:T;
	public var active:Int = -1;
	@:unobservable var given:T;

	public function new(value:T) {
		this.value = value;
		given = value;
	}

	public function adopt(next:T):Void {
		if (next == given)
			return;
		given = next;
		value = next;
	}
}

/** Reads and writes the fields through a receiver whose type argument is erased here. */
function choose<T>(chosen:Chosen<T>, next:T):Void {
	var activate = (index:Int) -> {
		if (index > 0)
			chosen.active = index;
	};
	activate(3);
	chosen.value = next;
}

// The fields of a generic observable class are tracked when its constructor and methods write them and when a generic
// function, which reaches the object through its erased type, reads and writes them: an effect reading them runs again.
function main():Int {
	var text = new Chosen("a"), number = new Chosen(1.5);
	var runs = 0, seen = "", active = 0;
	var effect = new Effect(() -> {
		runs++;
		seen = text.value;
		active = number.active;
	});
	ReactiveRuntime.flushEffects();
	if (runs != 1 || seen != "a" || active != -1)
		return 1;
	choose(text, "b");
	ReactiveRuntime.flushEffects();
	if (runs != 2 || seen != "b")
		return 2;
	text.adopt("c");
	ReactiveRuntime.flushEffects();
	if (runs != 3 || seen != "c")
		return 3;
	choose(number, 2.5);
	ReactiveRuntime.flushEffects();
	effect.dispose();
	if (runs != 4 || active != 3 || number.value != 2.5)
		return 4;
	return 42;
}
