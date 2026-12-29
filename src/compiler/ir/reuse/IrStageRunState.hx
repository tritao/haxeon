package compiler.ir.reuse;

import compiler.ir.IrFunction;
import compiler.query.NarrowColumn;

/**
 * The state a stage's run (`IrStageQueries.runState`, unparted or one per `part`) keeps for `IrFunctionStages.run`'s `O(changed)`
 * incremental propagation: a warm cache (`IrStageMemos.stageRuns`), changed in place by each run.
 */
class IrStageRunState {
	/** The run (`IrStageChanges.producer`) whose output the last run's input was; 0 when not known. */
	public var received = 0;

	/** The last run's number when it named its output to the next stage (`IrStageChanges.producer`); else 0. */
	public var sent = 0;

	/** Whether the last run was told what changed before it (`IrStageChanges`), so it compared those positions alone. */
	public var toldChanges = false;

	/** Filled on the first warm lookup and discarded whenever the stage cannot prove stable input names. */
	public var positions:Null<Array<Int>> = null;
	public var lastInput:Null<IrFunctionList> = null;
	public var lastBaseline:Null<Array<IrFunction>> = null;
	public var lastOutput:Null<IrFunctionList> = null;
	public var lastSlots:Null<NarrowColumn> = null;
	public var lastSummaries:Null<Array<Int>> = null;
	public var lastRequestIndices:Null<Array<Int>> = null;
	public var lastRunRevision:Int = 0;

	/** The number of the run whose input `lastInput` holds (`IrStageRun`), or 0. */
	public var lastRun:Int = 0;

	public var hasPartFact:Bool = false;
	public var lastPartFact:Int = 0;
	public var lastPartFunctions:Null<Array<IrFunction>> = null;

	public function new() {}

	/** The entries `lastBaseline` has room for since it was last held between builds (`Arrays.fitted`). */
	var baselineRoom = 0;

	var fitted:Null<Array<IrFunction>> = null;

	public function fitBaseline():Void {
		var held = lastBaseline;
		if (held == null || (held == fitted && held.length <= baselineRoom))
			return;
		baselineRoom = compiler.core.Arrays.roomFor(held.length);
		fitted = compiler.core.Arrays.fitted(held);
		lastBaseline = fitted;
	}

	/** Makes `lastOutput` hold `output`, writing the pages that change. */
	public function holdOutput(output:Array<IrFunction>):Void {
		var held = lastOutput;
		if (held == null)
			lastOutput = IrFunctionList.of(output, lastInput);
		else
			held.assign(output, held);
	}

	public function reset():Void {
		received = 0;
		sent = 0;
		toldChanges = false;
		positions = null;
		lastInput = null;
		lastBaseline = null;
		fitted = null;
		lastOutput = null;
		lastSlots = null;
		lastSummaries = null;
		lastRequestIndices = null;
		lastRunRevision = 0;
		lastRun = 0;
		hasPartFact = false;
		lastPartFact = 0;
		lastPartFunctions = null;
	}
}
