package compiler.types.typing;

import compiler.core.Parallel;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.types.TypedAst.TypedFunction;

/**
 * What many typed functions reach, each name once, read on the threads: a function's body names what it reaches by itself, while
 * the main thread follows the names one after another. Which thread met a name first depends on the scheduling, so nothing
 * may depend on the order of the names. See docs/design/PARALLEL_FRONTEND.md.
 */
class ReachedNames {
	/** The names given to `note`, and those given to `create`. */
	public final noted:Map<String, Bool> = [];

	public final created:Map<String, Bool> = [];

	/** Put in `noted` and `created`; one of each, as a reader asks for them once per function. */
	final note:(String) -> Void;

	final create:(String) -> Void;

	function new() {
		note = name -> noted.set(name, true);
		create = name -> created.set(name, true);
	}

	/** What `read`, given each of `functions` with where to put the names, puts there. `read` runs on any thread. */
	public static function of(functions:Array<TypedFunction>,
			@:escaping read:(TypedFunction, (String) -> Void, (String) -> Void) -> Void):ReachedNames {
		var count = functions.length,
			threads = count < IrFunctionStages.PARALLEL_MIN_FUNCTIONS ? 1 : IrFunctionStages.irThreads(),
			all = new ReachedNames();
		if (threads <= 1) {
			for (fn in functions)
				read(fn, all.note, all.create);
			return all;
		}
		var found:Array<ReachedNames> = [], lock = new sys.thread.Mutex();
		Parallel.forEachWith(count, threads, () -> {
			var names = new ReachedNames();
			lock.acquire();
			found.push(names);
			lock.release();
			return names;
		}, (index, names) -> read(functions[index], names.note, names.create));
		for (names in found) {
			for (name in names.noted.keys())
				all.noted.set(name, true);
			for (name in names.created.keys())
				all.created.set(name, true);
		}
		return all;
	}
}
