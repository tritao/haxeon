using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.reuse.IrLiveness;
import compiler.ir.reuse.IrStageMemos;

/**
 * Each walk the prune reads publishes one liveness value per function (`IrLiveness`): reached, a declaration only, or unreached. A
 * warm build after an edit of a reached body that changes what the body calls but not what is reached walks again and changes the
 * liveness of no function, so the prune and the dispatch walk's unreached set are last build's objects; one after an edit that
 * leaves the body's edges walks nothing again; and one after an edit that makes functions live or dead changes the liveness of
 * those functions and of no other. Each warm module is a fresh build's, as it is and checking its reuse.
 *
 * An edit that makes a function of a loaded class live or dead, one that uses no enum, closure, value or nullable scalar, leaves the
 * steps after the prune that read every function held (`IrWalkMemo.inertWhen`): they walk nothing again, and checking reuse walks
 * each again once and finds what it held.
 *
 * The verifier keeps its prepared program across each edit that leaves the declarations the same (`IrVerifyAnswers.reusedPrepare`),
 * one that makes a function live or dead among them: it prepares only the functions that joined or left the program, and checking
 * reuse finds the kept program the same as a fresh one. A function of a class not loaded before brings the class's declaration,
 * so the program is prepared again.
 */
class ReachabilityWarmEditMain {
	static final usedSource = "class Used { public static function one():Int return 1; "
		+ "public static function two():Int return 2; public static function three():Int return 3; }";
	static final spareSource = "class Spare { public static function run():Int return helper() + 1; "
		+ "static function helper():Int return 4; }";
	/** Gives each step after the prune that reads every function something to read: enums, a boxed struct-payload enum, a closure, a nullable scalar. */
	static final shapesSource =
		"struct Dim { public var w:Int; public var label:String; public function new(w:Int, label:String) { this.w = w; this.label = label; } }\n"
		+ "enum Flag { Off; On; }\nenum Shape { Dot; Box(size:Int); }\nenum Holder { Empty; Hold(d:Dim, next:Holder); }\n"
		+ "class Shapes { var x:Null<Int>; public function new() x = 1; "
		+ "public static function area(v:Int):Int { var f = v > 1 ? On : Off; var s = v > 3 ? Box(v) : Dot; "
		+ "var h = v > 2 ? Hold(new Dim(v, \"a\"), Empty) : Empty; var hv = switch h { case Hold(d, _): d.w; case Empty: 0; }; "
		+ "var g = (k:Int) -> k + v; var o:Null<Int> = v > 2 ? v : null; "
		+ "return (f == On ? 1 : 0) + hv + switch s { case Box(q): q + g(1) + (o == null ? 0 : o); case Dot: 1; }; } "
		+ "public function get():Int return x == null ? 0 : x; }";

	static final mainSource =
		"class Main { static function main():Int return Shapes.area(4) + new Shapes().get() + Used.one() + Used.two(); }";

	static function initialSources():Map<String, String>
		return [
			"Used.hx" => usedSource,
			"Spare.hx" => spareSource,
			"Shapes.hx" => shapesSource,
			"Main.hx" => mainSource
		];

	/** The steps after the prune that read every function and take a function that gives them nothing as inert. */
	static function inertSteps(memos:IrStageMemos):Map<String, compiler.ir.reuse.IrWalkMemo<Dynamic, Dynamic>>
		return [
			"scalar-argument-choice" => cast compiler.ir.passes.scalars.IrScalarArguments.CHOICE.of(memos),
			"scalar-closure-choice" => cast compiler.ir.passes.scalars.IrScalarClosures.CHOICE.of(memos),
			"inline-enum-eligibility" => cast compiler.ir.passes.enums.IrInlineEnumEligibility.STEP.of(memos),
			"inline-enum-payloads-choice" => cast compiler.ir.passes.enums.IrInlineEnumPayloads.CHOICE.of(memos),
			"closed-tag-choice" => cast compiler.ir.passes.enums.IrClosedEnumTagAbi.CHOICE.of(memos),
			"enum-dispatch-reach" => cast compiler.ir.passes.enums.IrEnumDynamicDispatch.OBSERVED.of(memos),
			"nullable-scalar-choice" => cast compiler.ir.passes.nullability.IrNullableScalarFlow.CHOICE.of(memos),
			"optional-scalar-flow-choice" => cast compiler.ir.passes.nullability.IrOptionalScalarFlow.CHOICE.of(memos)
		];

	/** The per-function stages a stage that keeps the places of its functions, or the start of the assembly, comes before. */
	static final toldStages = [
		compiler.ir.passes.IrTargetLowering.STAGE,
		compiler.ir.passes.enums.IrEnumDynamicDispatch.STAGE,
		"typed-interface-calls"
	];

	/** The choices of the scalar passes, which settle by a stage run's changed positions (`IrWalkMemo.settle`). */
	static function choiceWalks(memos:compiler.ir.reuse
		.IrStageMemos):Map<String, compiler.ir.reuse.IrWalkMemo<Dynamic, Dynamic>>
		return [
			"scalar-argument-choice" => cast compiler.ir.passes.scalars.IrScalarArguments.CHOICE.of(memos),
			"scalar-closure-choice" => cast compiler.ir.passes.scalars.IrScalarClosures.CHOICE.of(memos),
			"nullable-scalar-choice" => cast compiler.ir.passes.nullability.IrNullableScalarFlow.CHOICE.of(memos),
			"optional-scalar-flow-choice" => cast compiler.ir.passes.nullability.IrOptionalScalarFlow.CHOICE.of(memos)
		];

	static function checkOutputChanges():Void {
		var changes = new compiler.ir.pipeline.IrFunctionStages.IrStageChanges();
		changes.produced(8, 7, [1, 4], 5);
		var run = changes.outputRun(7), positions = run.changed;
		if (run.since != 7 || run.number != 8 || positions == null || positions.join(",") != "1,4,5,6")
			throw "appended helpers missing from stage changes";
		changes.keepBefore(3);
		var shortened = changes.outputRun(5).changed;
		if (shortened == null || shortened.join(",") != "1,3,4")
			throw "stage changes must cover the entire unknown suffix once";
		changes.forget();
		if (changes.outputRun(5).since != 0)
			throw "forgotten stage changes must require a full comparison";
	}

	static function main():Void {
		checkOutputChanges();
		var failures:Array<String> = [];
		edit(failures, "a reached body that calls another reached function", files -> files.set("Used.hx",
			StringTools.replace(usedSource, "one():Int return 1;", "one():Int return two() - 1;")), Walked, [],
			PrepareExpected.Kept(0, 0));
		edit(failures, "a reached body whose calls stay the same", files -> files.set("Used.hx",
			StringTools.replace(usedSource, "one():Int return 1;", "one():Int return 5;")), Held, [],
			PrepareExpected.Kept(0, 0));
		edit(failures, "a call that makes a function and its callee live", files -> files.set("Main.hx",
			StringTools.replace(mainSource, "Used.two();", "Used.two() + Spare.run();")), Walked,
			["Spare.run", "Spare.helper"], Prepared);
		edit(failures, "a call removed that makes one function dead", files -> files.set("Main.hx",
			StringTools.replace(mainSource, " + Used.two()", "")), Walked, ["Used.two"], PrepareExpected.Kept(0, 1),
			true);
		edit(failures, "a call that makes an unreached function of a loaded class live", files -> files.set("Main.hx",
			StringTools.replace(mainSource, "Used.two();", "Used.two() + Used.three();")), Walked, ["Used.three"],
			PrepareExpected.Kept(1, 0), true);
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build changes the liveness of exactly the functions whose reach an edit changed");
	}

	/**
	 * Builds the sources, applies `change` and builds again in the same session: each walk the prune reads is `walk` again, and the
	 * liveness of exactly the functions of `flipped` changes. When none changes, the prune's result and the unreached set are last
	 * build's objects. Then the same checking its reuse, where every walk publishes again and the caches are not kept. With
	 * `unrelated`, the flipped functions give the steps after the prune nothing (`inertSteps`): each step held, and checking reuse
	 * walked each again only to compare. The verifier's prepared program is `prepare`.
	 */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void, walk:WalkExpected,
			flipped:Array<String>, prepare:PrepareExpected, unrelated = false):Void {
		for (check in [false, true])
			try {
				var files = initialSources(), session = newCompiler(files, check);
				session.compile("Main");
				var memos = session.sessionScope.stageMemos,
					pruned = memos.entryPruneCache.value(0),
					unreached = memos.dispatchWalkCache,
					steps = inertSteps(memos),
					walks = [for (name => step in steps) name => step.walkCount],
					checked = [for (name => step in steps) name => step.checkedJoins],
					verifier = memos.verifyAnswers,
					fullPrepares = verifier.fullPrepares,
					keptPrepares = verifier.keptPrepares,
					changedPrepares = verifier.changedPrepares,
					comparedPrepares = verifier.comparedPrepares,
					eligibility = compiler.ir.passes.enums.IrInlineEnumEligibility.STEP.of(memos),
					eligibilityChanges = eligibility.settledByChanges,
					choices = choiceWalks(memos),
					byChanges = [for (name => choice in choices) name => choice.settledByChanges];
				for (name => count in walks)
					if (count == 0)
						throw '$name did not run, so the edit tells nothing of it';
				change(files);
				for (path => text in files)
					session.update(path, text);
				session.addSourceRoot("stdlib");
				var before = session.state.queries.revision,
					warm = session.compile("Main"),
					fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				for (key in [IrEntryPrune.DISPATCH_LIVENESS, IrEntryPrune.PRUNE_LIVENESS]) {
					var liveness = memos.liveness(key), where = key.name();
					if (!check && liveness.put != (walk == Walked))
						throw '$where: the walk was ${liveness.put ? "walked again" : "held"}';
					var changed = liveness.changed.copy(), expected = flipped.copy();
					changed.sort(Reflect.compare);
					expected.sort(Reflect.compare);
					if (changed.join(",") != expected.join(","))
						throw '$where: the liveness of [${changed.join(", ")}] changed, not of [${expected.join(", ")}]';
					for (name in flipped)
						if (liveness.changedAt(name) <= before)
							throw '$where: the liveness of $name did not change in the database';
					for (name in ["Main.main", "Used.one"])
						if (liveness.changedAt(name) > before)
							throw '$where: the liveness of $name changed in the database';
					if (liveness.stateOf("Used.one") != Reached)
						throw '$where: Used.one is not reached';
				}
				var full = verifier.fullPrepares - fullPrepares,
					kept = verifier.keptPrepares - keptPrepares,
					changedOnly = verifier.changedPrepares - changedPrepares,
					compared = verifier.comparedPrepares - comparedPrepares;
				switch prepare {
					case Kept(joined, left):
						if (kept != 1 || full != (check ? 1 : 0) || compared != (check ? 1 : 0))
							throw 'the verifier kept its prepared program $kept times, prepared it $full times and compared it '
								+ '$compared times';
						if (verifier.joinedLast != joined || verifier.leftLast != left)
							throw 'the verifier prepared ${verifier.joinedLast} functions that joined and ${verifier.leftLast} '
								+ 'that left, not $joined and $left';
						// An edit that leaves every function in its place is planned from the ones it changed alone, which
						// checking reuse compares with the program prepared afresh.
						if (joined == 0 && left == 0 && changedOnly != 1)
							throw 'the verifier compared every function to update its prepared program, not the changed ones';
						// So do the choices of the scalar passes, which checking reuse compares with every position.
						if (joined == 0 && left == 0)
							for (name => choice in choices)
								if (choice.settledByChanges - (byChanges.get(name) ?? 0) != 1)
									throw '$name compared every function to settle its reads, not the changed ones';
						// Eligibility consumes the tag stage's output. Check mode rebuilds that output without a delta.
						if (!check && joined == 0 && left == 0
							&& eligibility.settledByChanges != eligibilityChanges + 1)
							throw "inline enum eligibility did not use the tag stage's changed positions";
						// Changing call edges forces a full inliner run. A body-only edit can pass changes on to cleanup.
						if (!check && walk == Held) {
							var cleanup =
								memos.stage(compiler.ir.passes.cleanup.IrPostInlineCleanup.STAGE).lastRunState(null);
							if (cleanup == null || !cleanup.toldChanges)
								throw "post-inline cleanup did not receive the inliner's changes";
						}
						// Each stage that keeps the places of its functions hands the changes on, so the next per-function stage
						// compares the changed positions alone: from the start of the assembly, after the walks, after a stage
						// that reads its pass into the tables (`done`). Checking reuse takes no such shortcut.
						if (!check && joined == 0 && left == 0)
							for (name in toldStages) {
								var run = memos.stage(name).lastRunState(null);
								if (run == null || !run.toldChanges)
									throw 'stage $name compared every function with its last input, not the changed ones';
							}
					case Prepared:
						if (kept != 0 || full != 1)
							throw 'the verifier kept its prepared program $kept times and prepared it $full times';
				}
				if (unrelated)
					for (name => step in steps) {
						var walked = step.walkCount - (walks.get(name) ?? 0),
							compared = step.checkedJoins - (checked.get(name) ?? 0);
						if (!check && walked != 0)
							throw '$name walked again, though the functions made live or dead give it nothing';
						if (check && (compared != 1 || walked != 1))
							throw '$name was walked $walked times and compared $compared times, not once and once';
					}
				if (!check && flipped.length == 0) {
					var prunedNow = memos.entryPruneCache.value(0), unreachedNow = memos.dispatchWalkCache;
					if (pruned == null || prunedNow == null || prunedNow.result != pruned.result)
						throw "the prune ran again, though no function's liveness changed";
					if (unreached == null || unreachedNow == null || unreachedNow.unreached != unreached.unreached)
						throw "the unreached set was made again, though no function's liveness changed";
				}
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", checked" : "") + ": " + Std.string(error));
			}
	}

	/** Inlining is off, so the program's functions are the sources' and each call stays a call. */
	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.developmentMetadata = false;
		session.options = new CompileOptions({inlining: false, checkReuse: check, verifyIr: true});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}

/** Whether a warm build keeps the verifier's prepared program, preparing the functions that joined and left, or prepares it again. */
enum PrepareExpected {
	Kept(joined:Int, left:Int);
	Prepared;
}

/** Whether a warm build walks again (the walk's reads changed) or holds the walk. */
enum WalkExpected {
	Walked;
	Held;
}
