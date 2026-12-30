package compiler.types.analysis;

import compiler.types.analysis.Scope.LocalBinding;
import compiler.types.analysis.Scope.LoopLocals;

/**
 * The tables questions about a `Scope` fill and are done with before they return: each thread keeps one, whatever function it types.
 * Whoever fills a table empties it when done, so between questions a scratch holds nothing of any function; none asks another
 * question that needs the same table meanwhile. A scope's own records are never here: `ScopePool` reuses those, and only of a
 * function that no deferred closure keeps a scope of.
 */
class ScopeScratch {
	@:processWide("per-thread tables of the questions about scopes, which the typing workers ask")
	static final threadScratch = new std.thread.ThreadLocal<Null<ScopeScratch>>();

	/** The locals visible from a scope, outermost first. */
	public final visible:Array<LocalBinding> = [];

	/** The names met in a walk of `visible`. */
	public final names:Map<String, Bool> = [];

	/** The places a join merges. */
	public final joined:Map<FlowPlace, Bool> = [];

	/** The places met in a walk of a branch's facts. */
	public final places:Map<FlowPlace, Bool> = [];

	/** What `Scope.loopLocals` gives, and whether a loop still reads it: one entered meanwhile gets its own. */
	final loop:LoopLocals = emptyLoop();

	var loopTaken = false;

	function new() {}

	/** The calling thread's scratch. */
	public static function worker():ScopeScratch {
		var current = threadScratch.value;
		if (current == null) {
			current = new ScopeScratch();
			threadScratch.value = current;
		}
		return current;
	}

	/** Drops the calling thread's scratch and its pool of scopes, for a host between builds. */
	public static function release():Void {
		threadScratch.value = null;
		ScopePool.release();
	}

	static function emptyLoop():LoopLocals
		return {
			innermost: [],
			names: [],
			privateMaps: [],
			arrays: [],
			primitiveMaps: []
		};

	/** An empty `LoopLocals`, until `giveBack`. */
	public function takeLoop():LoopLocals {
		if (loopTaken)
			return emptyLoop();
		loopTaken = true;
		return loop;
	}

	/** Ends the use of one `takeLoop` gave. */
	public function giveBack(used:LoopLocals):Void {
		if (used != loop)
			return;
		used.innermost.truncate(0);
		used.names.truncate(0);
		used.privateMaps.truncate(0);
		used.arrays.truncate(0);
		used.primitiveMaps.truncate(0);
		loopTaken = false;
	}
}
