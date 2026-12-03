import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import std.test.Expect;

class PointerAllocationCensus {
	static var dispatcher:EventDispatcher;
	public static function prepare():Void {
		dispatcher = new EventDispatcher(new FocusManager());
		dispatcher.pointerMove(1.0, 1.0);
	}
	public static function perform(n:Int):Int {
		for (i in 0...n) dispatcher.pointerMove(i, i);
		return n;
	}
}

/** Moving the pointer allocates nothing. */
@:test function pointerMovesAllocateNothing():Void {
	PointerAllocationCensus.prepare();
	var result = 0;
	Allocations.expectNone("pointer-moves", () -> result = PointerAllocationCensus.perform(1024));
	Expect.equal(result, 1024);
}
