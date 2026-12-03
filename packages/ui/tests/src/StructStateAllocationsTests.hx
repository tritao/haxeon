import haxeon.ui.core.BuildContext;
import haxeon.ui.core.State;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.WidgetId;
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

class StateAllocationCensus {
	static var anchor:StateAllocationAnchor;
	static var state:State<StateAllocationValue>;
	public static function prepare():Void {
		anchor = new StateAllocationAnchor(7);
		var build = new BuildContext(new StateStore());
		state = build.state(new WidgetId(1), new StateAllocationValue(0, anchor));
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

/** Writing and reading a struct state value allocates nothing. */
@:test function structStateAllocatesNothing():Void {
	StateAllocationCensus.prepare();
	var result = 0;
	Allocations.expectNone("struct-state", () -> result = StateAllocationCensus.perform(1024));
	Expect.equal(result, 523776);
}
