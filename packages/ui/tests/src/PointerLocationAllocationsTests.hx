import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import std.test.Expect;

class PointerAllocationCensus {
	final dispatcher:EventDispatcher;
	public function new() {
		dispatcher = new EventDispatcher(new FocusManager());
		dispatcher.pointerMove(1.0, 1.0);
	}
	public function perform(n:Int):Int {
		for (i in 0...n) dispatcher.pointerMove(i, i);
		return n;
	}
}

/** Moving the pointer allocates nothing. */
@:test function pointerMovesAllocateNothing():Void {
	var census = new PointerAllocationCensus();
	var result = 0;
	Expect.noAllocations("pointer-moves", () -> result = census.perform(1024));
	Expect.equal(result, 1024);
}
