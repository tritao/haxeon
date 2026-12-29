package compiler.ir.pipeline;

import compiler.core.Parallel;
import compiler.ir.IrFunction;
import std.collections.ReadonlyArray;

/**
 * What each function's body gives a stage of a compile outside a session, read on the IR threads where there are many functions and
 * handed back in program order, so the stage works out the same whatever read it. A read may use only its function and its thread's
 * `state`. In a session the stage keeps what a function gave instead (`IrContributionSummary`, `IrWalkMemo`).
 */
class IrColdReads {
	/** How many threads read `count` functions. */
	public static inline function threads(count:Int):Int
		return count < IrFunctionStages.PARALLEL_MIN_FUNCTIONS ? 1 : IrFunctionStages.irThreads();

	/** What `read` gives of each function, by its place; `state` makes what a thread's reads share. */
	public static function each<S, T>(functions:Array<IrFunction>, @:escaping state:() -> S,
			@:escaping read:(IrFunction, S) -> Null<T>):Array<Null<T>> {
		var count = functions.length, found:Array<Null<T>> = [];
		found.resize(count);
		Parallel.forEachWith(count, threads(count), state,
			(index, shared) -> found[index] = read(functions[index], shared));
		return found;
	}

	/** Every item `read` lists of a function, in program order. */
	public static function all<S, T>(functions:Array<IrFunction>, @:escaping state:() -> S,
			@:escaping read:(IrFunction, S) -> ReadonlyArray<T>):Array<T> {
		var items:Array<T> = [];
		for (listed in each(functions, state, (fn, shared) -> {
			var given = read(fn, shared);
			given.length == 0 ? null : given;
		}))
			if (listed != null)
			for (item in listed)
			items.push(item);
		return items;
	}
}
