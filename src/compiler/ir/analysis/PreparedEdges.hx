package compiler.ir.analysis;

import compiler.core.Parallel;
import compiler.ir.IrFunction;
import compiler.ir.analysis.IrEdges;
import compiler.ir.pipeline.IrFunctionStages;

/**
 * The edges (`IrEdges.ofTypes`) of many functions, read before a reachability walk asks for them, so that they are read on the IR
 * threads: what a function gives depends on its body alone, while the walk follows what it is given one function after another. The
 * walk takes a function's edges by the function, so what it follows, and in which order, is the same with them or without. See
 * docs/design/PARALLEL_FRONTEND.md.
 */
class PreparedEdges {
	/** By the id of a function's name, the function and its edges: two functions of one name leave the last. */
	final byName:Map<Int, PreparedFunction> = [];

	public function new() {}

	/** The edges of `functions`, or null where reading them as the walk reaches them is as fast. */
	public static function of(functions:Array<IrFunction>):Null<PreparedEdges> {
		var threads = IrFunctionStages.irThreads(), count = functions.length;
		if (threads <= 1 || count < IrFunctionStages.PARALLEL_MIN_FUNCTIONS)
			return null;
		var read:Array<Null<IrEdges>> = [];
		read.resize(count);
		Parallel.forEachWith(count, threads, IrEdges.scratch,
			(index, scratch) -> read[index] = IrEdges.copyOfTypes(functions[index], scratch));
		var prepared = new PreparedEdges();
		for (index in 0...count) {
			var edges = read[index];
			if (edges != null)
				prepared.put(functions[index], edges);
		}
		return prepared;
	}

	/** Holds `edges`, read from `fn`, until they are taken. */
	public function put(fn:IrFunction, edges:IrEdges):Void
		byName.set(fn.symbol.id, new PreparedFunction(fn, edges));

	/** The edges held for `fn`, which are let go, or null when there are none. */
	public function take(fn:IrFunction):Null<IrEdges> {
		var held = byName.get(fn.symbol.id);
		if (held == null || held.fn != fn)
			return null;
		byName.remove(fn.symbol.id);
		return held.edges;
	}
}

private class PreparedFunction {
	public final fn:IrFunction;
	public final edges:IrEdges;

	public function new(fn:IrFunction, edges:IrEdges) {
		this.fn = fn;
		this.edges = edges;
	}
}
