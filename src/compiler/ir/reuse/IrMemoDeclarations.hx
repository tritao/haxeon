package compiler.ir.reuse;

import compiler.ir.reuse.IrContributionKey.IrContributionDeclaration;
import compiler.ir.reuse.IrContributionSummary.IrSummaryDeclaration;
import compiler.ir.reuse.IrStepKey.IrStepDeclaration;

/**
 * Everything the session's memos hold, as the pipeline that runs the steps declares it (`IrPipeline.memoDeclarations`): the session
 * registers it all when it starts, and a step reads only what is declared.
 */
class IrMemoDeclarations {
	/** What whole-program steps read of each function alone (`IrContributionKey`, `IrKeptKey`). */
	public final contributions:Array<IrContributionDeclaration>;

	/** The whole-program walks and steps (`IrWalkKey`, `IrStepKey`). */
	public final steps:Array<IrStepDeclaration>;

	/** The contribution summaries (`IrSummaryKey`). */
	public final summaries:Array<IrSummaryDeclaration>;

	/** The per-function stages that keep a memo, by name (`IrFunctionStages.run`). */
	public final stages:Array<String>;

	/** The kinds the stages share (`IrStageMemos.sharedStage`). */
	public final sharedStages:Array<IrSharedStage>;

	/** The configurations inline enum lanes are laid out in (`IrInlineEnumLayout.configurations`). */
	public final laneConfigurations:Array<String>;

	public function new(contributions:Array<IrContributionDeclaration>, steps:Array<IrStepDeclaration>,
			summaries:Array<IrSummaryDeclaration>, stages:Array<String>, sharedStages:Array<IrSharedStage>,
			laneConfigurations:Array<String>) {
		this.contributions = contributions;
		this.steps = steps;
		this.summaries = summaries;
		this.stages = stages;
		this.sharedStages = sharedStages;
		this.laneConfigurations = laneConfigurations;
	}
}

/** A kind the stages share for the functions each derives or adds (`IrStageMemos.sharedStage`). */
typedef IrSharedStage = {
	final name:String;
	final settles:Bool;
}
