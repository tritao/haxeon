package compiler.syntax;

/** A local of an `async` body kept in a one-element array, which outlives the state that declares it (`AsyncLowerer`). */
final class AsyncSlot {
	/** The body whose steps read and write it as their own. */
	public final plan:AsyncPlan;

	/** The local's name in the source, or what the lowering keeps in it. */
	public final name:String;

	/** Whether a closure writes it, so that any call may: otherwise only the steps of `plan` do. */
	public var closureWritten = false;

	public function new(plan:AsyncPlan, name:String) {
		this.plan = plan;
		this.name = name;
	}
}

/** What flow analysis needs of one state of an `async` body beside its statements. */
final class AsyncState {
	/** Whether it runs after an `await`: other code may have run since the state that jumped to it. */
	public var resumes = false;

	/** The slots written before control can come back to this state: a loop's, or those of a `try` body its handler follows. Null for a state only entered from states before it. */
	public var rewritten:Null<Array<AsyncSlot>> = null;

	/** The first state of the `try` body whose exceptions this state handles, or -1. */
	public var handles = -1;

	public function new() {}
}

/**
 * How the states of a lowered `async` body follow each other. The typer meets them as the cases of one `switch`, each apart from
 * the others, so what one proved of a local reaches the next only through this (`compiler.types.analysis.AsyncFacts`).
 */
final class AsyncPlan {
	/** What the name of each local the lowering makes begins with. */
	public static inline final PREFIX = "__async_";

	/** The parameter of a lowered body's step: the task it is the body of (`std.async.FutureState`). */
	public static inline final TASK = "__async_task";

	/** The members of the task that flow analysis knows: its state's number, and what registers and runs its cleanups. */
	public static inline final STATE = "state";

	public static inline final DEFERS = "defers";
	public static inline final UNWIND = "unwind";

	/** The call, of the step's closure alone, whose value is the task: the closure's environment, which is an `AsyncTask`. */
	public static inline final MAKE = "$async.task";

	/** What the generated reason of the step's closure begins with. */
	public static inline final STEP_REASON = "async:step:";

	/** What that of the slot for the outcome of a body with cleanups does. */
	public static inline final RESULT_REASON = "async:result:";

	public final states:Array<AsyncState> = [];

	/** The slots each loop within a state writes, by the loop's position (`recordLoop`). */
	final loops:Map<Int, Array<AsyncSlot>> = [];

	public function new() {}

	/** The loop at `position` writes `slots`: any loop there, since syntax made for one source loop can be at the same position. */
	public function recordLoop(position:Int, slots:Array<AsyncSlot>):Void {
		var known = loops.get(position);
		loops.set(position, known == null ? slots : known.concat(slots));
	}

	/** The slots the loop at `position` writes, or null when the body has no such loop within a state. */
	public function slotsWrittenBy(position:Int):Null<Array<AsyncSlot>>
		return loops.get(position);
}
