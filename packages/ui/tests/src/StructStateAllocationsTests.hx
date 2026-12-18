import std.test.Expect;

class StateAllocationAnchor {
	public final value:Int;
	public function new(value:Int) this.value = value;
}

struct StateAllocationValue implements Equatable {
	public final number:Int;
	public final anchor:StateAllocationAnchor;
	public function new(number:Int, anchor:StateAllocationAnchor) {
		this.number = number;
		this.anchor = anchor;
	}
	public function equals(other:StateAllocationValue):Bool return number == other.number && anchor == other.anchor;
}

/** A mount state holding a struct in an observable field. */
class StateAllocationHolder implements Observable {
	public var value:StateAllocationValue;
	public function new(value:StateAllocationValue) this.value = value;
}

class StateAllocationCensus {
	static var anchor:StateAllocationAnchor;
	static var state:StateAllocationHolder;
	public static function prepare():Void {
		anchor = new StateAllocationAnchor(7);
		state = new StateAllocationHolder(new StateAllocationValue(0, anchor));
	}
	public static function perform(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			state.value = new StateAllocationValue(i, anchor);
			var value = state.value;
			if (value.anchor != anchor) return -1;
			total += value.number;
		}
		return total;
	}
}

/** Writing and reading a struct in a state's observable field allocates nothing. */
@:test function structStateAllocatesNothing():Void {
	StateAllocationCensus.prepare();
	var result = 0;
	Expect.noAllocations("struct-state", () -> result = StateAllocationCensus.perform(1024));
	Expect.equal(result, 523776);
}
