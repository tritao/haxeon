package compiler.ir.pipeline;

import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.IrFunction;
import compiler.ir.pipeline.IrFunctionStages.IrStageChanges;
import compiler.ir.Ir.IrProgram;
import compiler.ir.analysis.IrEntryPrune.IrPruneWatch;

/**
 * One named step of an `IrPipeline` stage list: an existing pass (or a group of calls that ran back to back) wrapped as it is, from
 * the program to the program. The lists are built once; a build runs them with its own `IrPipelineContext`. `IrAssemblyStage` is the
 * same for the program under assembly (`IrAssembly`): two classes rather than one with a type parameter, because the self-hosted
 * compiler erases the type parameter of a function-typed field to one signature.
 */
class IrStage extends IrStageHooks {
	public final run:(IrProgram, IrPipelineContext) -> IrProgram;

	/** When the stage runs (`runs`); null runs it always. */
	var enabled:Null<(IrProgram, IrPipelineContext) -> Bool> = null;

	/** Per-function pass factory and completion hook when this stage is an `IrFunctionPass` stage. */
	public var makePass(default, null):Null<(IrProgram, IrPipelineContext) -> IrFunctionPass> = null;

	public var donePass(default, null):Null<(IrProgram, IrFunctionPass) -> IrProgram> = null;

	/** Optional session-aware runner that reads and updates `IrStageChanges` directly. */
	public var runWithChanges(default, null):Null<(IrProgram, IrPipelineContext, IrStageChanges) -> IrProgram> = null;

	/** Whether a cold-run fused window may fuse the following stage even when `donePass` is non-null. */
	public var allowsFusionAcrossDone(default, null) = false;

	public function new(name:String, @:escaping run:(IrProgram, IrPipelineContext) -> IrProgram) {
		super(name);
		this.run = run;
	}

	public function withPass(@:escaping make:(IrProgram, IrPipelineContext) -> IrFunctionPass,
			?done:(IrProgram, IrFunctionPass) -> IrProgram):IrStage {
		makePass = make;
		donePass = done;
		return this;
	}

	public function withChanges(@:escaping run:(IrProgram, IrPipelineContext, IrStageChanges) -> IrProgram):IrStage {
		runWithChanges = run;
		return this;
	}

	public function fusesAcrossDone():IrStage {
		allowsFusionAcrossDone = true;
		return this;
	}

	/** The stage leaves each function it is given in its place (`IrStageHooks.placesKept`). */
	public function keepsPlaces():IrStage {
		placesKept = true;
		return this;
	}

	/** The stage never mutates its input `functions` array in place, so a borrowed stage baseline stays shared. */
	public function readsFunctions():IrStage {
		functionsReadOnly = true;
		return this;
	}

	public function when(@:escaping predicate:(IrProgram, IrPipelineContext) -> Bool):IrStage {
		enabled = predicate;
		return this;
	}

	/** Only a release build runs the stage (`IrStageHooks.releaseOnly`). */
	public function inRelease():IrStage {
		releaseOnly = true;
		return this;
	}

	/** Whether the build runs the stage. Asked once per run, as the stage is reached. */
	public function runs(program:IrProgram, context:IrPipelineContext):Bool {
		var predicate = enabled;
		return (!releaseOnly || context.isRelease()) && (predicate == null || predicate(program, context));
	}

	/** The stage keeps memos of its own (`IrFunctionStages`), a kind of the session's under its name. */
	public var memoizes(default, null) = false;

	public function memoized():IrStage {
		memoizes = true;
		return this;
	}

	/**
	 * A whole-program step can recreate an unchanged function (e.g. a declaration stub or a folded body).
	 * Restore the previous identity before downstream stages key their queries on it, just as assembly
	 * stages do. Per-function passes and change-aware runners manage their own outputs.
	 */
	public function runSettled(program:IrProgram, context:IrPipelineContext):IrProgram {
		var memos = context.stageMemos;
		if (memos == null || memoizes || runWithChanges != null || placesKept)
			return run(program, context);
		var since = IrFunction.versionsGiven(), result = run(program, context);
		memos.settle(name, result.functions, since, context.passScratch.bodyBuilder);
		return result;
	}
}

/** What every stage declares besides its pass: its name and the early prune's check hooks. */
class IrStageHooks {
	/** The stage's name, also the name its time and allocation are recorded under (`IrPassMeter`). */
	public final name:String;

	/**
	 * Check mode of the early prune (`IrEntryPrune.checkRemoved`): after this stage, run or not, nothing may call a function the prune
	 * removed. The text names the stage in the failure.
	 */
	public var pruneCheck(default, null):Null<String> = null;

	/**
	 * The stage only makes the program smaller or faster, and only a release build runs it (`IrPipelineContext.isRelease`): no other
	 * stage and no backend may need what it does, so a program means the same with and without it.
	 */
	public var releaseOnly(default, null) = false;

	/** The early prune: after this stage, run or not, the pipeline watches what it removed until the list ends (`IrEntryPrune.watch`). */
	public var prunePoint(default, null) = false;

	/**
	 * The stage leaves each function it is given in its place, the same object: it may read them, freeze them and add functions
	 * after them, never replace, drop or reorder one. What changed before it then still describes the functions after it
	 * (`IrStageChanges`), so the next per-function run compares only those and what the stage added; any other stage that is not a
	 * per-function run clears them. `--check-reuse` compares the places after each such stage.
	 */
	public var placesKept(default, null) = false;

	/**
	 * Whether the stage treats its input `functions` array as read-only (never pushing, splicing, or overwriting elements in place),
	 * so `IrStageList` / `IrAssemblyStageList` need not detach `memos.borrowedBaseline` before running it.
	 */
	public var functionsReadOnly(default, null) = false;

	function new(name:String)
		this.name = name;

	function setPruneCheck(label:Null<String>):Void
		pruneCheck = label == null ? name : label;

	function setPrunePoint():Void
		prunePoint = true;

	/**
	 * Counts the stored bodies decoded from here on as read by `name` (`IrFunctionTable.readBy`), in a session; returns the reader
	 * before it, which the caller restores. A stage that throws leaves its name, which only the next build's labels replace.
	 */
	public static function reading(context:IrPipelineContext, name:String):String {
		var memos = context.stageMemos;
		return memos == null ? "" : memos.table.readBy(name);
	}

	/**
	 * The stage census: marks every function of a stage's input as input and not read (`IrFunction.census`) before the stage runs;
	 * returns how many there are.
	 */
	public static function censusStart(functions:Array<IrFunction>):Int {
		for (fn in functions)
			fn.census = IrFunction.CENSUS_INPUT;
		return functions.length;
	}

	/**
	 * Records in `meter` what the stage did to the functions: how many it read, made (an object not in its input) and dropped (an
	 * input function not in its output), and clears the marks of its output. A dropped function counts as read, as a stage reads
	 * what it replaces; its marks stay until a stage is given it again.
	 */
	public static function census(name:String, inputCount:Int, output:Array<IrFunction>,
			meter:compiler.core.IrPassMeter):Void {
		var read = 0, made = 0, kept = 0;
		for (fn in output) {
			var marks = fn.census;
			if (marks & IrFunction.CENSUS_INPUT != 0)
				kept++;
			else
				made++;
			if (marks & IrFunction.CENSUS_READ != 0)
				read++;
			fn.census = 0;
		}
		meter.functions(name, read + inputCount - kept, made, inputCount - kept);
	}

	/** The check-mode hooks after `stage`, whether it ran or not; `functions` are the program's after it. */
	public static function after(stage:IrStageHooks, functions:Array<IrFunction>, context:IrPipelineContext):Void {
		var label = stage.pruneCheck;
		if (label != null && context.checkPrune)
			IrEntryPrune.checkRemoved(label, functions, context.pruned);
		if (stage.prunePoint) {
			context.checkPrune = context.pruneFromEntry && context.options.checkReuse;
			IrEntryPrune.watching(context.checkPrune ? new IrPruneWatch(context.pruned, context.prunedMethods) : null);
		}
	}

	/** The peak probe's mark after a stage that ran (`PeakProbe`), whether or not the compile meters its passes. */
	public static function mark(name:String):Void {
		if (compiler.core.PeakProbe.on())
			compiler.core.PeakProbe.mark("pass-" + name);
	}

	/** `--check-reuse`: stage `name`, which keeps the places of the functions it is given (`placesKept`), left `given` in `now`. */
	public static function checkPlaces(name:String, given:Array<IrFunction>, now:Array<IrFunction>):Void {
		if (now.length < given.length)
			throw new compiler.core.InternalError('--check-reuse: stage $name keeps the places of its functions but dropped some');
		for (index in 0...given.length)
			if (now[index] != given[index])
				throw new compiler.core.InternalError('--check-reuse: stage $name keeps the places of its functions but replaced '
					+ given[index].name + ' at $index');
	}
}

/** A stage of the program under assembly. */
class IrAssemblyStage extends IrStageHooks {
	public final run:(IrAssembly, IrPipelineContext) -> IrAssembly;

	/** When the stage runs (`runs`); null runs it always. */
	var enabled:Null<(IrAssembly, IrPipelineContext) -> Bool> = null;

	/** Per-function pass factory and completion hook when this stage is an `IrFunctionPass` stage. */
	public var makePass(default, null):Null<(IrAssembly, IrPipelineContext) -> IrFunctionPass> = null;

	public var donePass(default, null):Null<(IrAssembly, IrFunctionPass) -> Void> = null;

	/** Optional session-aware runner that reads and updates `IrStageChanges` directly. */
	public var runWithChanges(default, null):Null<(IrAssembly, IrPipelineContext, IrStageChanges) -> IrAssembly> = null;

	/** Whether a cold-run fused window may fuse the following stage even when `donePass` is non-null. */
	public var allowsFusionAcrossDone(default, null) = false;

	public function new(name:String, @:escaping run:(IrAssembly, IrPipelineContext) -> IrAssembly) {
		super(name);
		this.run = run;
	}

	public function withPass(@:escaping make:(IrAssembly, IrPipelineContext) -> IrFunctionPass,
			?done:(IrAssembly, IrFunctionPass) -> Void):IrAssemblyStage {
		makePass = make;
		donePass = done;
		return this;
	}

	public function withChanges(@:escaping run:(IrAssembly, IrPipelineContext,
		IrStageChanges) -> IrAssembly):IrAssemblyStage {
		runWithChanges = run;
		return this;
	}

	public function fusesAcrossDone():IrAssemblyStage {
		allowsFusionAcrossDone = true;
		return this;
	}

	/**
	 * Where the functions whose places the stage keeps (`IrStageHooks.placesKept`) end, read before it runs: the length of its input
	 * unless `keepsPlaces` names a place of the assembly's, before which the stage keeps them and from which it may rewrite them.
	 */
	var placesEnd:Null<(IrAssembly) -> Int> = null;

	/** The stage leaves each function it is given in its place (`IrStageHooks.placesKept`), or each before `end` when given. */
	public function keepsPlaces(?end:(IrAssembly) -> Int):IrAssemblyStage {
		placesKept = true;
		placesEnd = end;
		return this;
	}

	/** The stage never mutates its input `functions` array in place, so a borrowed stage baseline stays shared. */
	public function readsFunctions():IrAssemblyStage {
		functionsReadOnly = true;
		return this;
	}

	/** The end of the places the stage keeps in `assembly`, read before it runs (`keepsPlaces`). */
	public function keptPlaces(assembly:IrAssembly):Int {
		var end = placesEnd, count = assembly.functions.length;
		if (end == null)
			return count;
		var place = end(assembly);
		return place < count ? place : count;
	}

	public function when(@:escaping predicate:(IrAssembly, IrPipelineContext) -> Bool):IrAssemblyStage {
		enabled = predicate;
		return this;
	}

	/** Only a release build runs the stage (`IrStageHooks.releaseOnly`). */
	public function inRelease():IrAssemblyStage {
		releaseOnly = true;
		return this;
	}

	/** Whether the build runs the stage. Asked once per run, as the stage is reached. */
	public function runs(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var predicate = enabled;
		return (!releaseOnly || context.isRelease()) && (predicate == null || predicate(assembly, context));
	}

	/** `label` names the stage in a failure; the stage name by default. */
	public function checksPrune(?label:String):IrAssemblyStage {
		setPruneCheck(label);
		return this;
	}

	public function prunes():IrAssemblyStage {
		setPrunePoint();
		return this;
	}

	/** The stage keeps memos of its own (`IrFunctionStages`), so the list does not settle after it. */
	public var memoizes(default, null) = false;

	/** The stage already settles every function it creates (e.g. through `IrDerivedHelpers`), so the list skips `settle`. */
	public var settledByStage(default, null) = false;

	public function memoized():IrAssemblyStage {
		memoizes = true;
		return this;
	}

	public function selfSettled():IrAssemblyStage {
		settledByStage = true;
		return this;
	}

	/**
	 * Runs the stage; in a session, what a stage without memos of its own made is last build's when made the same
	 * (`IrStageMemos.settle`).
	 */
	public function runSettled(assembly:IrAssembly, context:IrPipelineContext, kept = 0):IrAssembly {
		var memos = context.stageMemos;
		if (memos == null || memoizes)
			return run(assembly, context);
		// A stage that keeps the places before `kept` made nothing there.
		var since = IrFunction.versionsGiven(), result = run(assembly, context);
		memos.settle(name, result.functions, since, context.passScratch.bodyBuilder, kept);
		return result;
	}

	public function runSettledWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:IrStageChanges):IrAssembly {
		var runner = runWithChanges;
		if (runner == null) {
			changes.clear();
			return runSettled(assembly, context);
		}
		var memos = context.stageMemos;
		if (memos == null || memoizes || settledByStage)
			return runner(assembly, context, changes);
		var since = IrFunction.versionsGiven(), result = runner(assembly, context, changes);
		memos.settle(name, result.functions, since, context.passScratch.bodyBuilder, 0);
		return result;
	}
}

/** An ordered list of program stages and the loop that runs them, with the metering the stages declare. */
class IrStageList {
	public final name:String;
	public final stages:Array<IrStage>;

	public function new(name:String, stages:Array<IrStage>) {
		this.name = name;
		this.stages = stages;
	}

	public function run(program:IrProgram, context:IrPipelineContext):IrProgram {
		if (context.stageMemos == null && context.meter == null)
			return runColdFused(program, context);
		var memos = context.stageMemos,
			changes = memos != null && memos.assemblyChanges != null && memos.assemblyChangesProgram == program
				? memos.assemblyChanges : new IrStageChanges();
		if (memos != null) {
			memos.assemblyChanges = null;
			memos.assemblyChangesProgram = null;
		}
		for (stage in stages) {
			if (memos != null)
				memos.chainRuns(program.functions);
			if (stage.runs(program, context)) {
				var reader = IrStageHooks.reading(context, stage.name);
				var meter = context.meter;
				if (meter != null) {
					if (memos != null)
						program.functions = memos.detachBorrowed(program.functions);
					var input = IrStageHooks.censusStart(program.functions),
						before = meter.start();
					changes.clear();
					program = stage.runSettled(program, context);
					meter.stop(stage.name, before);
					IrStageHooks.census(stage.name, input, program.functions, meter);
				} else {
					var make = stage.makePass, runner = stage.runWithChanges;
					if (make != null) {
						var pass = make(program, context),
							functions = IrFunctionStages.run(stage.name, pass, program.functions, context.stageMemos,
								context.passScratch.bodyBuilder, null, changes);
						program.functions = functions;
						var done = stage.donePass;
						if (done != null) {
							program = done(program, pass);
							// A program `done` made has functions of its own, not the ones the changes describe.
							if (program.functions != functions)
								changes.clear();
						}
					} else if (runner != null) {
						if (memos != null)
							program.functions = memos.detachBorrowed(program.functions);
						program = runner(program, context, changes);
					} else if (stage.placesKept) {
						if (memos != null && !stage.functionsReadOnly)
							program.functions = memos.detachBorrowed(program.functions);
						var given = context.options.checkReuse ? program.functions.copy() : null;
						program = stage.runSettled(program, context);
						if (given != null)
							IrStageHooks.checkPlaces(stage.name, given, program.functions);
					} else {
						if (memos != null)
							program.functions = memos.detachBorrowed(program.functions);
						changes.clear();
						program = stage.runSettled(program, context);
					}
				}
				if (memos != null)
					memos.visits.after(stage.name, changes.previous != 0);
				IrStageHooks.reading(context, reader);
				IrStageHooks.mark(stage.name);
			}
		}
		if (memos != null) {
			program.functions = memos.detachBorrowed(program.functions);
			var prevObj = memos.prevFinalObjects,
				prevEnum = memos.prevFinalEnums,
				prevIface = memos.prevFinalInterfaces,
				prevStat = memos.prevFinalStatics,
				prevNat = memos.prevFinalNatives,
				prevCNat = memos.prevFinalCNatives;
			var sameObj = !memos.checks && prevObj != null
				&& compiler.ir.IrDeclarationEquality.sameObjects(prevObj, program.objects);
			var sameEnum = !memos.checks && prevEnum != null
				&& compiler.ir.IrDeclarationEquality.sameEnums(prevEnum, program.enums);
			var sameIface = !memos.checks && prevIface != null
				&& compiler.ir.IrDeclarationEquality.sameInterfaces(prevIface, program.interfaces);
			var sameStat = !memos.checks && prevStat != null
				&& compiler.ir.IrDeclarationEquality.sameStaticFields(prevStat, program.staticFields);
			var sameNat = !memos.checks && prevNat != null
				&& compiler.ir.IrDeclarationEquality.sameNatives(prevNat, program.natives);
			var sameCNat = !memos.checks && prevCNat != null
				&& compiler.ir.IrDeclarationEquality.sameCNatives(prevCNat, program.cNatives);
			changes.tablesUnchanged = !memos.checks
				&& memos.prevFinalClassIds == program.classIds.ids
				&& sameObj && sameEnum && sameIface && sameStat && sameNat && sameCNat;
			if (!memos.checks) {
				if (!sameObj)
					memos.prevFinalObjects = program.objects.copy();
				if (!sameEnum)
					memos.prevFinalEnums = program.enums.copy();
				if (!sameIface)
					memos.prevFinalInterfaces = program.interfaces.copy();
				if (!sameStat)
					memos.prevFinalStatics = program.staticFields.copy();
				if (!sameNat)
					memos.prevFinalNatives = program.natives.copy();
				if (!sameCNat)
					memos.prevFinalCNatives = program.cNatives.copy();
				memos.prevFinalClassIds = program.classIds.ids;
			}
			memos.finalChanges = changes;
			memos.finalChangesProgram = program;
		}
		return program;
	}

	function runColdFused(program:IrProgram, context:IrPipelineContext):IrProgram {
		var index = 0,
			total = stages.length,
			pendingIndex = -1,
			pendingPass:Null<IrFunctionPass> = null,
			pendingSummaries:Null<Array<Int>> = null;
		while (index < total) {
			var stage = stages[index];
			if (!stage.runs(program, context)) {
				index++;
				continue;
			}
			var makePass = stage.makePass;
			if (makePass == null) {
				program = stage.run(program, context);
				IrStageHooks.mark(stage.name);
				index++;
				continue;
			}
			var leader:IrFunctionPass = (pendingIndex == index && pendingPass != null) ? pendingPass : makePass(program,
				context);
			var preSummaries = pendingIndex == index ? pendingSummaries : null;
			pendingIndex = -1;
			pendingPass = null;
			pendingSummaries = null;

			var followers:Array<IrFunctionPass> = [],
				followerStages:Array<IrStage> = [],
				preSummarizeNext:Null<IrFunctionPass> = null;
			if (leader.parallel() && leader.appendsOnly()) {
				var nextIndex = index + 1;
				while (nextIndex < total) {
					var prevStage = followerStages.length == 0 ? stage : followerStages[followerStages.length - 1];
					var prevPass = followers.length == 0 ? leader : followers[followers.length - 1];
					if (!prevPass.appendsOnly() || (prevStage.donePass != null && !prevStage.allowsFusionAcrossDone))
						break;
					var candidate = stages[nextIndex];
					if (!candidate.runs(program, context))
						break;
					var candMake = candidate.makePass;
					if (candMake == null)
						break;
					var candPass = candMake(program, context);
					if (!candPass.hasPrepare() && candPass.parallel()) {
						followers.push(candPass);
						followerStages.push(candidate);
						nextIndex++;
					} else {
						pendingIndex = nextIndex;
						pendingPass = candPass;
						if (candPass.hasSummary() && candPass.parallelSummarize())
							preSummarizeNext = candPass;
						break;
					}
				}
			}

			var onLeaderDone:Null<(Array<IrFunction>) -> Void> = stage.donePass == null ? null : fns -> {
				program.functions = fns;
				var done = stage.donePass;
				if (done != null)
					program = done(program, leader);
			};
			var onFollowerDone:Null<Array<Null<(Array<IrFunction>) -> Void>>> = null;
			for (fIndex in 0...followerStages.length) {
				var fStage = followerStages[fIndex], fPass = followers[fIndex];
				if (fStage.donePass != null) {
					if (onFollowerDone == null) {
						onFollowerDone = [];
						onFollowerDone.resize(followerStages.length);
					}
					onFollowerDone[fIndex] = fns -> {
						program.functions = fns;
						var done = fStage.donePass;
						if (done != null)
							program = done(program, fPass);
					};
				}
			}

			var result = IrFunctionStages.runColdWindow(stage.name, leader, followers, preSummarizeNext, preSummaries,
				program.functions, onLeaderDone, onFollowerDone);
			var lastStage = followerStages.length == 0 ? stage : followerStages[followerStages.length - 1];
			if (lastStage.donePass == null)
				program.functions = result.functions;
			if (preSummarizeNext != null)
				pendingSummaries = result.nextSummaries;
			IrStageHooks.mark(stage.name);
			for (fStage in followerStages)
				IrStageHooks.mark(fStage.name);
			index += 1 + followerStages.length;
		}
		return program;
	}

	/** The stage names in order. */
	public function names():Array<String>
		return [for (stage in stages) stage.name];
}

/** The stage list of the program under assembly, with the metering and the early prune's check hooks its stages declare. */
class IrAssemblyStageList {
	/** The name putting the input into the session's database is metered under (`IrStageMemos.startBuild`). */
	public static inline final INPUT = "assembly-input";

	public final name:String;
	public final stages:Array<IrAssemblyStage>;

	public function new(name:String, stages:Array<IrAssemblyStage>) {
		this.name = name;
		this.stages = stages;
	}

	public function run(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var watches = false, memos = context.stageMemos, changes = new IrStageChanges();
		// A session reuses what the stages made of each function (`IrStageMemos`).
		if (memos != null) {
			var meter = context.meter, before = meter == null ? null : meter.start();
			memos.startBuild(assembly.functions, context.options.checkReuse, changes);
			var prevObj = memos.prevAssemblyObjects,
				prevEnum = memos.prevAssemblyEnums,
				prevIface = memos.prevAssemblyInterfaces,
				prevStat = memos.prevAssemblyStatics,
				prevNat = memos.prevAssemblyNatives,
				prevCNat = memos.prevAssemblyCNatives;
			changes.tablesUnchanged = !memos.checks
				&& prevObj != null && prevEnum != null && prevIface != null
				&& prevStat != null && prevNat != null && prevCNat != null
				&& compiler.ir.IrDeclarationEquality.sameObjects(prevObj, assembly.objects)
				&& compiler.ir.IrDeclarationEquality.sameEnums(prevEnum, assembly.enums)
				&& compiler.ir.IrDeclarationEquality.sameInterfaces(prevIface, assembly.interfaces)
				&& compiler.ir.IrDeclarationEquality.sameStaticFields(prevStat, assembly.staticFields)
				&& compiler.ir.IrDeclarationEquality.sameNatives(prevNat, assembly.natives)
				&& compiler.ir.IrDeclarationEquality.sameCNatives(prevCNat, assembly.cNatives);
			if (!changes.tablesUnchanged)
				changes.impact = compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.ALL;
			if (!memos.checks) {
				memos.prevAssemblyObjects = assembly.objects.copy();
				memos.prevAssemblyEnums = assembly.enums.copy();
				memos.prevAssemblyInterfaces = assembly.interfaces.copy();
				memos.prevAssemblyStatics = assembly.staticFields.copy();
				memos.prevAssemblyNatives = assembly.natives.copy();
				memos.prevAssemblyCNatives = assembly.cNatives.copy();
			}
			if (meter != null && before != null)
				meter.stop(INPUT, before);
			IrStageHooks.mark(INPUT);
		}
		try {
			if (memos == null && context.meter == null && !context.options.checkReuse) {
				var index = 0,
					total = stages.length,
					pendingIndex = -1,
					pendingPass:Null<IrFunctionPass> = null,
					pendingSummaries:Null<Array<Int>> = null;
				while (index < total) {
					var stage = stages[index];
					if (!stage.runs(assembly, context)) {
						IrStageHooks.after(stage, assembly.functions, context);
						watches = watches || stage.prunePoint;
						index++;
						continue;
					}
					var makePass = stage.makePass;
					if (makePass == null) {
						assembly = stage.runSettled(assembly, context);
						IrStageHooks.mark(stage.name);
						IrStageHooks.after(stage, assembly.functions, context);
						watches = watches || stage.prunePoint;
						index++;
						continue;
					}
					var leader:IrFunctionPass = (pendingIndex == index && pendingPass != null)
						? pendingPass : makePass(assembly,
						context);
					var preSummaries = pendingIndex == index ? pendingSummaries : null;
					pendingIndex = -1;
					pendingPass = null;
					pendingSummaries = null;

					var followers:Array<IrFunctionPass> = [],
						followerStages:Array<IrAssemblyStage> = [],
						preSummarizeNext:Null<IrFunctionPass> = null;
					if (leader.parallel() && leader.appendsOnly()) {
						var nextIndex = index + 1;
						while (nextIndex < total) {
							var prevStage = followerStages.length == 0
								? stage : followerStages[followerStages.length - 1];
							var prevPass = followers.length == 0 ? leader : followers[followers.length - 1];
							if (!prevPass.appendsOnly()
								|| (prevStage.donePass != null && !prevStage.allowsFusionAcrossDone))
								break;
							var candidate = stages[nextIndex];
							if (!candidate.runs(assembly, context))
								break;
							var candMake = candidate.makePass;
							if (candMake == null)
								break;
							var candPass = candMake(assembly, context);
							if (!candPass.hasPrepare() && candPass.parallel()) {
								followers.push(candPass);
								followerStages.push(candidate);
								nextIndex++;
							} else {
								pendingIndex = nextIndex;
								pendingPass = candPass;
								if (candPass.hasSummary() && candPass.parallelSummarize())
									preSummarizeNext = candPass;
								break;
							}
						}
					}

					var onLeaderDone:Null<(Array<IrFunction>) -> Void> = stage.donePass == null ? null : fns -> {
						assembly.functions = fns;
						var done = stage.donePass;
						if (done != null)
							done(assembly, leader);
					};
					var onFollowerDone:Null<Array<Null<(Array<IrFunction>) -> Void>>> = null;
					for (fIndex in 0...followerStages.length) {
						var fStage = followerStages[fIndex], fPass = followers[fIndex];
						if (fStage.donePass != null) {
							if (onFollowerDone == null) {
								onFollowerDone = [];
								onFollowerDone.resize(followerStages.length);
							}
							onFollowerDone[fIndex] = fns -> {
								assembly.functions = fns;
								var done = fStage.donePass;
								if (done != null)
									done(assembly, fPass);
							};
						}
					}

					var result = IrFunctionStages.runColdWindow(stage.name, leader, followers, preSummarizeNext,
						preSummaries, assembly.functions, onLeaderDone, onFollowerDone);
					var lastStage = followerStages.length == 0 ? stage : followerStages[followerStages.length - 1];
					if (lastStage.donePass == null)
						assembly.functions = result.functions;
					if (preSummarizeNext != null)
						pendingSummaries = result.nextSummaries;
					IrStageHooks.mark(stage.name);
					IrStageHooks.after(stage, assembly.functions, context);
					watches = watches || stage.prunePoint;
					for (fStage in followerStages) {
						IrStageHooks.mark(fStage.name);
						IrStageHooks.after(fStage, assembly.functions, context);
						watches = watches || fStage.prunePoint;
					}
					index += 1 + followerStages.length;
				}
			} else {
				for (stage in stages) {
					if (memos != null)
						memos.chainRuns(assembly.functions);
					if (stage.runs(assembly, context)) {
						var reader = IrStageHooks.reading(context, stage.name);
						var meter = context.meter;
						if (meter != null) {
							if (memos != null)
								assembly.functions = memos.detachBorrowed(assembly.functions);
							var input = IrStageHooks.censusStart(assembly.functions),
								before = meter.start();
							changes.clear();
							assembly = stage.runSettled(assembly, context);
							meter.stop(stage.name, before);
							IrStageHooks.census(stage.name, input, assembly.functions, meter);
						} else {
							var make = stage.makePass;
							if (memos != null && make != null) {
								var pass = make(assembly, context),
									functions = IrFunctionStages.run(stage.name, pass, assembly.functions, memos,
										context.passScratch.bodyBuilder, null, changes);
								assembly.functions = functions;
								var done = stage.donePass;
								if (done != null) {
									done(assembly, pass);
									// `done` reads the pass into the tables: a list it replaced is not the one the changes describe.
									if (assembly.functions != functions)
										changes.clear();
								}
							} else if (stage.runWithChanges != null) {
								if (memos != null)
									assembly.functions = memos.detachBorrowed(assembly.functions);
								assembly = stage.runSettledWithChanges(assembly, context, changes);
							} else if (stage.placesKept) {
								if (memos != null && !stage.functionsReadOnly)
									assembly.functions = memos.detachBorrowed(assembly.functions);
								var kept = stage.keptPlaces(assembly),
									given = context.options.checkReuse ? assembly.functions.slice(0, kept) : null;
								assembly = stage.runSettled(assembly, context, kept);
								changes.keepBefore(kept);
								if (given != null)
									IrStageHooks.checkPlaces(stage.name, given, assembly.functions);
							} else {
								if (memos != null)
									assembly.functions = memos.detachBorrowed(assembly.functions);
								changes.clear();
								assembly = stage.runSettled(assembly, context);
							}
						}
						if (memos != null)
							memos.visits.after(stage.name, changes.previous != 0);
						IrStageHooks.reading(context, reader);
						IrStageHooks.mark(stage.name);
					}
					IrStageHooks.after(stage, assembly.functions, context);
					watches = watches || stage.prunePoint;
				}
			}
		} catch (error:Exception) {
			// A pass that throws ends the run, and the watch with it: the next compile on this thread must not inherit it.
			if (memos != null)
				memos.borrowedBaseline = null;
			if (watches)
				IrEntryPrune.watching(null);
			throw error;
		}
		if (memos != null) {
			var detached = memos.detachBorrowed(assembly.functions);
			assembly.functions = detached;
			if (assembly.program != null) {
				assembly.program.functions = detached;
				memos.assemblyChanges = changes;
				memos.assemblyChangesProgram = assembly.program;
			}
		}
		// The watch ends with the list, as the prune's check mode covers only the passes after it.
		if (watches)
			IrEntryPrune.watching(null);
		return assembly;
	}

	/** The stage names in order. */
	public function names():Array<String>
		return [for (stage in stages) stage.name];
}
