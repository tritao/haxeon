package compiler.ir.pipeline;

import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import compiler.ir.reuse.IrFactReader;

/**
 * A stage before the encode point written per function, so a session reuses what it made of each function whose input and facts
 * are unchanged (`IrFunctionStages.run`). One object per run, made by the stage for that run: it holds the run's state.
 *
 * The run is: `summarize` each function, which depends on the function alone; `prepare` the whole-program step from the summaries;
 * `transform` each function, reading everything else it depends on through the reader (`IrFactReader.read`, computed by `fact`) and
 * asking for helpers through it (`IrFactReader.request`, made by `request`); `finish` the program from the rewritten functions.
 * A transform must read nothing about the program but through the reader, and have no side effect but its requests.
 *
 * A class, not an interface, as `IrFactSource` is: the run calls it per function.
 */
class IrFunctionPass extends IrFactSource {
	/** Whether `transform` (and `summarize`) are safe to run concurrently across functions on a cold (`memos == null`) run. */
	public function parallel():Bool
		return false;

	/** Whether `transform` is safe to run concurrently across cache-miss functions on a memoized (`memos != null`) run. */
	public function parallelMemoized():Bool
		return false;

	/**
	 * Whether `transform` uses the return value of `reader.read(kind, key)`. When `false`, parallel memoized workers record
	 * `(kind, key)` dependencies without invoking `pass.fact(kind, key)` on worker threads; facts are evaluated and committed
	 * sequentially on the main thread.
	 */
	public function readsFactValues():Bool
		return true;

	/** Optional setup run on the main thread right before dispatching a parallel memoized `transform` sweep. */
	public function prepareParallel():Void {}

	/** Whether `summarize` alone is safe to run concurrently across functions on a cold (`memos == null`) run. */
	public function parallelSummarize():Bool
		return parallel();

	/** Whether `summarize` is safe to run concurrently across unsummarized functions on a memoized (`memos != null`) run. */
	public function parallelMemoizedSummarize():Bool
		return parallelMemoized() && parallelSummarize();

	/**
	 * The opcodes the pass rewrites, or null for a pass that may rewrite any function. The run hands a function whose body has none
	 * of them on as it is, without a memo: such a function must be one `summarize` gives 0 and `transform` leaves alone, reading and
	 * asking for nothing. A stage that rewrites few functions saves its per-function cost on every build that way.
	 */
	public function rewrites():Null<Array<compiler.ir.IrOpcode>>
		return null;

	/**
	 * Whether a zero summary proves that `transform` returns the input without reading facts or asking for helpers.
	 * The session can memoize that answer directly, keeping the summary for later builds and restarts.
	 */
	public function skipsEmptySummary():Bool
		return false;

	/**
	 * Whether `summary` proves that `transform` returns the input without reading facts or asking for helpers
	 * (default: `summary == 0 && skipsEmptySummary()`). Passes whose summaries encode analysis-only bits alongside
	 * rewrite bits override this while keeping `skipsEmptySummary() == true` so skipped functions still persist
	 * their non-zero analysis summary without running `transform` or counting as a stage rewrite.
	 */
	public function skipsSummary(summary:Int):Bool
		return summary == 0 && skipsEmptySummary();

	/** Whether `summarize` computes per-function information (false when `summarize` always returns 0). */
	public function hasSummary():Bool
		return true;

	/** Whether `prepare` does whole-program setup before `transform` (false when `prepare` is a no-op). */
	public function hasPrepare():Bool
		return true;

	/** Whether `transform` reads the `IrFunctionIndex` passed to `prepare` concurrently across threads. */
	public function usesParallelIndex():Bool
		return true;

	/** Whether `transform` may ask for helpers through `reader.request(...)`. */
	public function makesRequests():Bool
		return true;

	/**
	 * Whether `finish(functions)` only returns `functions` unchanged or appends new helpers at the end, without
	 * dropping, reordering, or mutating existing elements or program object/interface/enum tables.
	 */
	public function appendsOnly():Bool
		return false;

	/**
	 * Whether `finish(functions)` hands each function it is given on in its place, the same object, adding functions only after them;
	 * unlike `appendsOnly`, it may change the program's tables. A session's run then tells the next stage the positions it changed
	 * (`IrStageChanges`), and `--check-reuse` checks the places after each `finish`.
	 */
	public function keepsPlaces():Bool
		return appendsOnly() || finishAppends();

	/**
	 * Whether `finish` hands on every function it is given and only appends, saying what by `finishAppended` (so it keeps the
	 * places, `keepsPlaces`): a session's run then appends those itself, to the output it wrote for the run when it wrote one, where
	 * a `finish` of its own would copy the program's functions to add them.
	 */
	public function finishAppends():Bool
		return false;

	/**
	 * The functions `finish(functions)` appends, in order, given the session's run (`IrStageRun`) or null outside one: called once
	 * per run in place of `finish` when `finishAppends`. The caller neither keeps nor changes the array, so a pass may return one
	 * it keeps.
	 */
	public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<IrStageRun>):Array<IrFunction>
		throw unimplemented();

	/**
	 * Whether every fact this pass computes is guaranteed unchanged from the previous run when `functions` has the same
	 * keys in the same order, `summariesChanged` is whether any function's `summarize()` result changed, and
	 * `signaturesChanged` is whether any function's declaration (role or signature) changed.
	 * Default `false` (conservative: `IrStageFacts.markReaders` re-evaluates every fact).
	 */
	public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return false;

	/** What the whole-program step needs of `fn`, as a number: it may depend on `fn` alone. */
	public function summarize(fn:IrFunction):Int
		throw unimplemented();

	/**
	 * The whole-program step, from the functions in program order and their summaries, which `names` indexes by name.
	 */
	public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void
		throw unimplemented();

	/**
	 * `prepare` in a session's run (`IrFunctionStages.run`), which `run` numbers and, when the stage's last run is known, tells how
	 * `functions` differ from that run's: a pass whose whole-program step keeps what it made of the last run's functions updates it
	 * from the functions that changed alone.
	 */
	public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:IrStageRun):Void {
		preparedUntold = true;
		prepare(functions, summaries, names);
	}

	/** Whether the whole-program step ran without being told what changed, for the count of what stages look at (`IrStageVisits`). */
	public var preparedUntold(default, null) = false;

	/** `fn` rewritten: `fn` itself when the stage leaves it alone. */
	public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction
		throw unimplemented();

	/**
	 * Makes the helper of `kind` (the stage's own numbering) for `type` and `name` (what else the stage keys the helper by, such as
	 * the static it checks), when it is not made yet; called in the order the rewrites asked.
	 */
	public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw unimplemented();

	/** The program's functions from the rewritten ones, in program order: the helpers the stage made added. */
	public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (!finishAppends())
			throw unimplemented();
		var added = finishAppended(functions, null);
		return added.length == 0 ? functions : functions.concat(added);
	}

	/**
	 * Like `finish(functions)`, given the session's run (`IrStageRun`) so a pass with a warm finish cache can inspect only
	 * `run.changed` instead of scanning every function. Default delegates to `finish(functions)`.
	 */
	public function finishRun(functions:Array<IrFunction>, run:IrStageRun):Array<IrFunction>
		return finish(functions);

	/**
	 * Whether `finish` / `finishRun` treats its `functions` argument as read-only (never mutating it in place), so
	 * `IrFunctionStages` can hand it the cached baseline directly without `copyFrom`.
	 */
	public function finishReadsOnly():Bool
		return finishAppends() || (keepsPlaces() && !makesRequests());

	/**
	 * Whether `finishRun` tracks its output layout across builds even when `keepsPlaces()` is false (for example, when `finish`
	 * drops functions compared to its input, yet preserves the places of its own previous output on warm hits).
	 */
	public function finishTracksOutput():Bool
		return false;

	/**
	 * When `finishTracksOutput()` is true and `finishRun` preserved the layout of its previous run's output, the output positions
	 * that changed relative to that previous output, in ascending order; null when the layout changed or is not known.
	 */
	public function finishChanged():Null<Array<Int>>
		return null;
}

/**
 * What a stage's facts are computed from (`IrStageFacts`): a per-function stage (`IrFunctionPass`), or a stage that drives its own
 * run and reads its facts through the database all the same (`IrInliner`). A class, not an interface: HashLink calls an
 * interface's methods by name, through a virtual made at each conversion, and a fact is read per function and stage.
 */
class IrFactSource {
	/** The space of the run its facts are computed in (`IrStageFacts.run`); -1 before one starts. */
	public var space = -1;

	/** The value of the stage's fact of `kind` and `key`, as the program stands in this run (after `prepare`, for a pass). */
	public function fact(kind:Int, key:String):Int
		throw unimplemented();

	/**
	 * The value of fact `id` (`fact`'s, of `kind` and `key`), whose value was `last` when it is `known`: for a stage whose facts are
	 * answers it compares with the ones they were worked out from, rather than values of their own (`IrVerifyStage`).
	 */
	public function factOf(id:Int, kind:Int, key:String, known:Bool, last:Int):Int
		return fact(kind, key);

	/**
	 * The object table this source's facts look objects up in, when it has kinds worked out from those objects alone
	 * (`readsObjectsAlone`); null for a source with none. Such a fact keeps the names it looked up, and a later run of the stage
	 * works it out again only when one of them names another object (`IrStageFacts.markReaders`).
	 */
	public function factObjects():Null<compiler.ir.IrObjectTable>
		return null;

	/**
	 * Whether a fact of `kind` is worked out from nothing of the program but the objects it looks up in `factObjects`, and of them
	 * only what `IrObjectTools.sameShape` compares. A kind that reads anything else, or through a cache another fact filled, is not.
	 */
	public function readsObjectsAlone(kind:Int):Bool
		return false;

	/** Whether the value of the fact being worked out names a function (`functionValue`); `IrStageFacts` clears and reads it. */
	@:allow(compiler.ir.reuse.IrStageFacts)
	var valueNamesFunction = false;

	/**
	 * `fn` as the value of the fact being worked out: its version (`IrFunction.version`), which names a function object of this
	 * process only, so a query store writes the value as the function it names (`IrFunctionTable.version`). A fact whose value is a
	 * function is given through this, never as a version read off the function.
	 */
	function functionValue(fn:IrFunction):Int {
		valueNamesFunction = true;
		return fn.version;
	}

	function unimplemented():compiler.core.InternalError
		return new compiler.core.InternalError("A stage defines every method its run calls");
}

/**
 * A helper a rewrite asked for (`IrFactReader.request`): the kind the stage numbers its helpers by, the type it is for, and the name
 * it is for when the stage keys it by one too.
 */
class IrStageRequest {
	public final kind:Int;
	public final type:IrType;
	public final name:Null<String>;

	public function new(kind:Int, type:IrType, name:Null<String>) {
		this.kind = kind;
		this.type = type;
		this.name = name;
	}

	/** Whether two lists of requests ask for the same helpers in the same order, for `--check-reuse`. */
	public static function same(left:Null<Array<IrStageRequest>>, right:Null<Array<IrStageRequest>>):Bool {
		var leftCount = left == null ? 0 : left.length, rightCount = right == null ? 0 : right.length;
		if (leftCount != rightCount)
			return false;
		if (left != null && right != null)
			for (index in 0...leftCount)
				if (left[index].kind != right[index].kind || left[index].name != right[index].name
					|| !IrVerifier.sameType(left[index].type, right[index].type))
					return false;
		return true;
	}
}

/**
 * A stage's run in a session (`IrFunctionPass.prepareRun`): its number, and the run of the stage whose input this one's equals but
 * at the positions `changed`, where a function with the same name number (`IrSymbol.functionKey`) took another's place: the two
 * inputs have the same length.
 */
class IrStageRun {
	/** This run's number, which no other run of the session has. */
	public final number:Int;

	/** The number of the run whose input this one's equals but at `changed`, or 0 when none is known. */
	public final since:Int;

	/** The positions whose function differs from that run's input, in order; null when `since` is 0. */
	public final changed:Null<std.collections.ReadonlyArray<Int>>;

	public function new(number:Int, since:Int, changed:Null<std.collections.ReadonlyArray<Int>>) {
		this.number = number;
		this.since = changed == null ? 0 : since;
		this.changed = this.since == 0 ? null : changed;
	}
}
