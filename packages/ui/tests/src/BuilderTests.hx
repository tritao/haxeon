import haxeon.ui.core.Builder;
import haxeon.ui.core.Handler;
import std.test.Expect;

/** A description holding a builder and a handler, compared by its synthesized equality. */
struct BuilderHolder implements Equatable {
	final rows:Builder<(Int) -> String>;
	final onPick:Handler<(Int) -> Void>;
}

function rowText(index:Int):String
	return 'row $index';

/**
 * A builder is equal to one holding the same function value, a function or a closure kept by the caller, and not to a
 * new closure; a handler beside it is equal whatever it holds.
 */
@:test function builderComparesTheFunctionValue():Void {
	var kept = (index:Int) -> 'kept $index';
	inline function holder(rows:(Int) -> String):BuilderHolder
		return new BuilderHolder(rows: new Builder(rows), onPick: new Handler(_ -> {}));
	if (holder(rowText) != holder(rowText)) return Expect.fail("the same function differs");
	if (holder(kept) != holder(kept)) return Expect.fail("the same closure differs");
	if (holder(kept) == holder(index -> 'kept $index')) return Expect.fail("a new closure is equal");
	if (new Builder(rowText).call(3) != "row 3") Expect.fail("the builder does not call its function");
}
