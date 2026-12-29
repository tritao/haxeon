package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/** A helper to make (`IrDerivedHelpers.make`). */
typedef IrDerivedJob = {
	final name:String;
	final make:(IrFactReader) -> IrFunction;
}

/**
 * The helpers a stage makes from the program's declarations rather than from its functions (the reflection helpers): each is made
 * through `IrFunctionStages.derived`, from its name, and reads what it is made of as facts whose value is a print of the declaration
 * (`print`, the stage's text of the declaration of a kind and key, interned). In a session a helper whose declarations print the same
 * is last build's; without one, nothing is printed.
 */
class IrDerivedHelpers extends IrFunctionPass {
	final stage:String;
	final stageMemos:Null<IrStageMemos>;
	public final builder:Null<IrBodyBuilder>;

	/** The text of the declaration of `kind` (the stage's numbering) and `key`, which the stage sets before it makes a helper. */
	public var print:(kind:Int, key:String) -> String = (_, _) -> "";

	/**
	 * What each helper made goes through, for a stage that runs after the target lowering: its helpers are generated IR too, whose
	 * target rules (`IrTargetLowering.lowerFunction`) no later stage applies. It reads nothing but the build's profile.
	 */
	public var lower:Null<(IrFunction) -> IrFunction> = null;

	/** Helpers for `stage`; in a session with `stageMemos`, frozen past the encode point. */
	public function new(stage:String, ?stageMemos:IrStageMemos, ?builder:IrBodyBuilder) {
		this.stage = stage;
		this.stageMemos = stageMemos;
		this.builder = builder;
		// The declarations are this run's: what a fact printed before is printed again when next asked for.
		if (stageMemos != null)
			stageMemos.stageFacts.run(stageMemos.database, stage + HELPERS, this);
	}

	/** What the space of the helpers' facts is named after the stage: the stage's own pass computes its own facts. */
	static inline final HELPERS = ":helpers";

	/**
	 * The helper `name`, which `make` makes, reading the declarations it is made of through the reader; with `input`, a rewrite of
	 * the function of that version (`IrFunctionStages.derived`), else made from its name alone.
	 */
	public function make(name:String, make:(IrFactReader) -> IrFunction, ?input:Int):IrFunction
		return IrFunctionStages.derived(stage, name, this, input ?? IrFunctionStages.FROM_NAME, stageMemos, builder,
			reader -> {
				var made = make(reader), lowering = lower;
				lowering == null ? made : lowering(made);
			});

	/** Whether the helpers go through a session's memos, one after the other, rather than each being made where `makeAll` runs it. */
	public inline function kept():Bool
		return stageMemos != null;

	/**
	 * `make` of each of `jobs`, in order. Outside a session a helper is a function of the declarations alone, so many are made on the
	 * IR threads: a job may only read what the stage worked out before.
	 */
	public function makeAll(jobs:Array<IrDerivedJob>):Array<IrFunction> {
		var count = jobs.length,
			threads = stageMemos == null && count >= PARALLEL_MIN_JOBS ? IrFunctionStages.irThreads() : 1;
		if (threads <= 1)
			return [for (job in jobs) make(job.name, job.make)];
		var made:Array<Null<IrFunction>> = [];
		made.resize(count);
		compiler.core.Parallel.forEachWith(count, threads, () -> 0,
			(index, _) -> made[index] = make(jobs[index].name, jobs[index].make), 8);
		return [for (index in 0...count)
			made[index] ?? throw new InternalError('$stage made no helper ${jobs[index].name}')];
	}

	/** The fewest helpers made on threads. */
	static inline final PARALLEL_MIN_JOBS = 32;

	override public function fact(kind:Int, key:String):Int {
		var known = stageMemos;
		return known == null ? 0 : known.stageFacts.intern(print(kind, key));
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction
		return fn;

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError('The helpers of $stage ask for no other helper');

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
