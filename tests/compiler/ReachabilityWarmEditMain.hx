using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.reuse.IrLiveness;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.QueryStore.StoredQueries;

/**
 * Each walk the prune reads publishes one liveness value per function (`IrLiveness`): reached, a declaration only, or unreached. A
 * warm build after an edit of a reached body that gives the walks no edge they had not followed, and still gives those it gave
 * first (`IrEdgeGivers`), walks nothing again, so the prune and the dispatch walk's unreached set are last build's objects; and
 * one after an edit that makes functions live or dead changes the liveness of those functions and of no other. Each warm module is a fresh build's, as it is and checking its reuse.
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
	static function choiceWalks(memos:compiler.ir
		.reuse.IrStageMemos):Map<String, compiler.ir.reuse.IrWalkMemo<Dynamic, Dynamic>>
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
			StringTools.replace(usedSource, "one():Int return 1;", "one():Int return two() - 1;")), HeldWithEdges, [],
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
		for (check in [false, true]) {
			callsMove(check, Project, "Used.two", " + Used.two()", "two() - 1");
			callsMove(check, Library, "std.text.Format.center", ' + std.text.Format.center("a", 2).byteLength()',
				'std.text.Format.center("b", 2).byteLength() - 1');
			callsMove(check, Specialization, "$generic:Gen.twice[layout]<String>", ' + Gen.twice("a").length',
				'Gen.twice("b").length - 1');
			closureJoins(check);
			declarationsChange(check);
			localFieldMoves(check);
			classGainsField(check);
			classGainsInertMethod(check);
			demandIrGeneration(check);
			wireArrayAnonymousCodec(check);
			classGainsMembers(check);
			inlinerComponentsFlip(check);
			unitsMarkHolds(check);
			unitsMarkHoldsConstants(check);
		}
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
					unreached = memos.dispatchWalkCache.value(0),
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
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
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
					var prunedNow = memos.entryPruneCache.value(0),
						unreachedNow = memos.dispatchWalkCache.value(0);
					if (pruned == null || prunedNow == null || prunedNow.result != pruned.result)
						throw "the prune ran again, though no function's liveness changed";
					if (unreached == null || unreachedNow == null || unreachedNow.unreached != unreached.unreached)
						throw "the unreached set was made again, though no function's liveness changed";
				}
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", checked" : "") + ": " + Std.string(error));
			}
	}

	/**
	 * Edits in a row, in one session, that move the calls of `callee` from one reached function to another, `Main.main` calling it as
	 * `call` and `Used.one` as `second`: the walks run again only when the function that gave the call first drops it, whoever still
	 * makes it, and every module is a fresh build's. So do the walks before lowering, which keep what gave each edge first
	 * (`EdgeGivers`): the demand walk walks whole again (`DemandedBodies`) and the program's units are marked afresh (`ProgramUnits`)
	 * only then, the demand walk only when the name of the call goes too (`kind`).
	 */
	static function callsMove(check:Bool, kind:CalleeKind, callee:String, call:String, second:String):Void {
		// Main asks for a specialization of its own, which no edit changes.
		var files = initialSources(),
			main = StringTools.replace(mainSource, "Used.two();",
				"Used.two() + Gen.twice(1).length" + (mainSource.contains(call) ? "" : call) + ";");
		files.set("Main.hx", main);
		files.set("Gen.hx", "class Gen { @:generic public static function twice<T>(x:T):Array<T> return [x, x]; }");
		var session = newCompiler(files, check);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos, scope = session.sessionScope;
		function edited(label:String, path:String, text:String, walks:Int, reached:LivenessExpected):Void {
			var before = [
				for (walk in [IrEntryPrune.DISPATCH_WALK, IrEntryPrune.PRUNE_WALK]) walk.of(memos).walkCount
			];
			var demand = scope.demandWalkGivers, units = scope.programUnits?.givers;
			if (demand == null || units == null)
				throw '$label: the session keeps no record of what gave each edge first';
			files.set(path, text);
			session.update(path, text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			var after = [
				for (walk in [IrEntryPrune.DISPATCH_WALK, IrEntryPrune.PRUNE_WALK]) walk.of(memos).walkCount
			];
			for (index in 0...after.length)
				if (after[index] - before[index] != walks)
					throw '$label: walk $index ran ${after[index] - before[index]} times, not $walks';
			// A record made again is a walk afresh.
			var whole = walks > 0 && kind != Specialization;
			if ((scope.demandWalkGivers != demand) != whole)
				throw '$label: the demand walk was ${whole ? "kept" : "walked whole"}';
			if ((scope.programUnits?.givers != units) != (walks > 0))
				throw '$label: the program\'s units were ${walks > 0 ? "extended" : "marked afresh"}';
			var live = kind == Project ? memos.liveness(IrEntryPrune.PRUNE_LIVENESS).stateOf(callee) == Reached
				: scope.programUnits?.has(callee) == true;
			if (live != (reached == Live))
				throw '$label: $callee is ${live ? "" : "not "}reached';
			// A function that left the program is unreached to the walks over IR too, as it is to a build that never had it.
			if (kind == Library && (memos.liveness(IrEntryPrune.PRUNE_LIVENESS).stateOf(callee) == Reached) != live)
				throw '$label: the walk over IR has $callee ${live ? "unreached" : "reached"}';
		}
		var calling = StringTools.replace(usedSource, "one():Int return 1;", 'one():Int return $second;'),
			without = StringTools.replace(main, call, "");
		edited("a second caller", "Used.hx", calling, 0, Live);
		edited("the second caller gone", "Used.hx", usedSource, 0, Live);
		edited("a second caller again", "Used.hx", calling, 0, Live);
		edited("the first caller gone", "Main.hx", without, 1, Live);
		edited("the last caller gone", "Used.hx", usedSource, 1, Dead);
	}

	/**
	 * A closure added to a program that has one: the walks go on from where they ended with the function and the capture record that
	 * joined, and start afresh when it goes. Every module is a fresh build's.
	 */
	static function closureJoins(check:Bool):Void {
		var files = initialSources(),
			first = StringTools.replace(usedSource, "one():Int return 1;",
				"one():Int { var kept = two(); var read = () -> kept - 1; return read(); }"),
			second = StringTools.replace(first, "var read =", "var other = () -> kept + 1; var read =");
		files.set("Used.hx", first);
		var session = newCompiler(files, check);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos, walks = [IrEntryPrune.DISPATCH_WALK, IrEntryPrune.PRUNE_WALK];
		function edited(label:String, text:String, grown:Int, walked:Int):Void {
			var grew = [for (walk in walks) walk.of(memos).growCount],
				ran = [for (walk in walks) walk.of(memos).walkCount];
			files.set("Used.hx", text);
			session.update("Used.hx", text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			for (index in 0...walks.length) {
				var memo = walks[index].of(memos);
				if (memo.growCount - grew[index] != grown || memo.walkCount - ran[index] != walked)
					throw '$label: walk $index went on ${memo.growCount - grew[index]} times and ran ${memo.walkCount - ran[index]}, not $grown and $walked';
			}
		}
		edited("a second closure", second, 1, 0);
		edited("the second closure gone", first, 0, 1);
		edited("a second closure again", second, 1, 0);
	}

	/**
	 * A body that stops naming a field it read through a local keeps the demand walk, whether or not the class still declares the
	 * field: such a name leads nowhere, so nothing was reached through it. Every module is a fresh build's.
	 */
	static function localFieldMoves(check:Bool):Void {
		var files = initialSources(),
			reading = StringTools.replace(usedSource, "one():Int return 1;",
				"one():Int { var box = new Box(); return box.width; }")
				+ " class Box { public var width:Int = 1; public var height:Int = 2; public function new() {} }";
		files.set("Used.hx", reading);
		var session = newCompiler(files, check);
		session.compile("Main");
		var scope = session.sessionScope;
		function edited(label:String, text:String):Void {
			var demand = scope.demandWalkGivers;
			if (demand == null)
				throw '$label: the session keeps no record of what gave each edge first';
			files.set("Used.hx", text);
			session.update("Used.hx", text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			if (scope.demandWalkGivers != demand)
				throw '$label: the demand walk was walked whole';
		}
		var other = StringTools.replace(reading, "return box.width;", "return box.height;");
		edited("another field of the local", other);
		edited("the field no longer read gone", StringTools.replace(other, "public var width:Int = 1; ", ""));
	}

	/**
	 * Edits in a row, in one session, of the declaration of a class the program creates: the demand walk keeps its result while the
	 * declaration still gives every edge it gave first and reaches nothing new (`DemandedBodies.followAgain`), and walks whole
	 * when a field brings a library type in or takes it out again. Every module is a fresh build's.
	 */
	static function declarationsChange(check:Bool):Void {
		var files = initialSources(), session = newCompiler(files, check);
		session.compile("Main");
		var scope = session.sessionScope;
		function edited(label:String, from:String, to:String, whole:Bool):Void {
			var demand = scope.demandWalkGivers, text = files.get("Shapes.hx") ?? "";
			if (demand == null)
				throw '$label: the session keeps no record of what gave each edge first';
			if (!text.contains(from))
				throw '$label: nothing to edit';
			text = StringTools.replace(text, from, to);
			files.set("Shapes.hx", text);
			session.update("Shapes.hx", text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			// A record made again is a walk afresh.
			if ((scope.demandWalkGivers != demand) != whole)
				throw '$label: the demand walk was ${whole ? "kept" : "walked whole"}';
		}
		edited("a field of a type the program creates", "var x:Null<Int>;",
			"var x:Null<Int>; var dim:Null<Dim> = null;", false);
		edited("the field of another type the program creates", "var dim:Null<Dim> = null;",
			"var dim:Null<Int> = null;",
			false);
		edited("the field gone", " var dim:Null<Int> = null;", "", false);
		edited("a field of a library type", "var x:Null<Int>;",
			"var x:Null<Int>; var buffer:Null<std.bytes.BytesBuffer> = null;", true);
		edited("the library type out of the field", "var buffer:Null<std.bytes.BytesBuffer> = null;",
			"var buffer:Null<Int> = null;", true);
		edited("an enum case of a type the program has", "enum Flag { Off; On; }",
			"enum Flag { Off; On; Sized(d:Dim); }",
			false);
		edited("a static field whose initializer calls a function", "var x:Null<Int>;",
			"var x:Null<Int>; static var start:Int = Used.three();", false);
		edited("the static field gone", " static var start:Int = Used.three();", "", false);
	}

	/**
	 * A class gains methods and fields: the walks go on with what it gained and what the code generated for it, and for a class that
	 * extends it, now calls. They start afresh when a method takes the place of an inherited one or goes. Every module is a fresh
	 * build's, and checking reuse walks each program again to compare.
	 */
	static function classGainsMembers(check:Bool):Void {
		var files = [
			"Base.hx" => "",
			"Main.hx" => "import Base; class Main { static function main():Int { var made = new Sub(3); "
				+ "var any:Dynamic = made; any.x = 4; var seen:Dynamic = any.x; var text = \"$any$seen\"; "
				+ "return made.x + made.same() + text.byteLength(); } }"
		];
		function base(inBase:String, inSub:String, inIdle:String):String
			return "class Base { public var x:Int; public function new(x:Int) this.x = x; public function same():Int return x; "
				+ inBase
				+ " }\nclass Sub extends Base { public function new(x:Int) super(x); " + inSub
				+ " }\nclass Idle { public function new() {} " + inIdle + " }";
		files.set("Base.hx", base("", "", ""));
		var session = newCompiler(files, check);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos, walks = [IrEntryPrune.DISPATCH_WALK, IrEntryPrune.PRUNE_WALK];
		function edited(label:String, inBase:String, inSub:String, inIdle:String, grown:Int, walked:Int):Void {
			var grew = [for (walk in walks) walk.of(memos).growCount],
				ran = [for (walk in walks) walk.of(memos).walkCount],
				text = base(inBase, inSub, inIdle);
			files.set("Base.hx", text);
			session.update("Base.hx", text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			for (index in 0...walks.length) {
				var memo = walks[index].of(memos);
				if (memo.growCount - grew[index] != grown || memo.walkCount - ran[index] != walked)
					throw '$label${check ? ", checked" : ""}: walk $index went on ${memo.growCount - grew[index]} times and ran ${memo.walkCount - ran[index]}, not $grown and $walked';
			}
		}
		var count = "public function count():Int return 7;",
			text = "public function toString():String return \"base\";";
		edited("a method nothing calls", count, "", "", 1, 0);
		edited("a method the string conversion of a class that extends it calls", count + text, "", "", 1, 0);
		edited("a method in place of the inherited one", count + text,
			"override public function toString():String return \"sub\";", "", 0, 1);
		edited("the methods gone", "", "", "", 0, 1);
		// A program that reads fields by name keeps the methods of every class, created or not.
		edited("a method of a class nothing creates", "", "", "public function toString():String return \"idle\";", 1,
			0);
	}

	/** Inlining is off, so the program's functions are the sources' and each call stays a call. */
	/**
	 * A reference class that gains a field: the inline enum eligibility takes of such a class the types its fields hold, so it holds
	 * its decision over a field of a type it takes nothing from (`IrInlineEnumEligibility.inertField`), and decides again over one
	 * that holds an enum.
	 */
	static function classGainsField(check:Bool):Void {
		var files = initialSources(), session = newCompiler(files, check);
		session.compile("Main");
		var step = compiler.ir.passes.enums.IrInlineEnumEligibility.STEP.of(session.sessionScope.stageMemos);
		function edited(label:String, field:String, grown:Int, walked:Int, expectDemandReuse:Bool = true):Void {
			var grew = step.growCount,
				ran = step.walkCount,
				snapBefore = session.sessionScope.demandIrSnapshot,
				text = StringTools.replace(shapesSource, "class Shapes { var x:Null<Int>;",
					'class Shapes { var x:Null<Int>; $field');
			files.set("Shapes.hx", text);
			session.update("Shapes.hx", text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			if (step.growCount - grew != grown || step.walkCount - ran != walked)
				throw '$label${check ? ", checked" : ""}: the eligibility went on ${step.growCount - grew} times and decided ${step.walkCount - ran}, not $grown and $walked';
			if (!check && expectDemandReuse && session.sessionScope.demandIrSnapshot != snapBefore)
				throw '$label: demandIrSnapshot was discarded though the gained field creates no new type';
			if (!check && !expectDemandReuse && session.sessionScope.demandIrSnapshot == snapBefore)
				throw '$label: demandIrSnapshot was reused though the gained field introduces an uncreated class';
		}
		edited("a field of a number", "var count:Int = 0;", 1, 0, true);
		edited("a field of a string", "var note:Null<String>;", 1, 0, true);
		edited("a field of an enum", "var held:Null<Shape>;", 0, 1, false);
		edited("the field of a string again", "var note:Null<String>;", 0, 1, false);
		edited("a field of an uncreated class", "var note:Null<String>; var spare:Null<Spare>;", 0, 1, false);
	}

	/**
	 * Method liveness flips (dead -> live and live -> dead) on a created class: adding or removing an inert method changes the
	 * pruned class's method table and function list, yet every inert post-prune step (`inertSteps` + `runtime-surface-needs`)
	 * holds its decision without re-walking (and under `--check-reuse` re-walks once and verifies equal digests). Making a
	 * method that names an enum live still triggers `inline-enum-eligibility` to decide again.
	 */
	static function classGainsInertMethod(check:Bool):Void {
		var files = initialSources();
		files.set("Shapes.hx", StringTools.replace(shapesSource,
			"public function get():Int return x == null ? 0 : x; }",
			"public function get():Int return x == null ? 0 : x; "
			+ "public function bonus():Int return 9; "
			+ "public function take(s:Shape):Int return switch s { case Dot: 1; case Box(n): n; }; }"));
		var session = newCompiler(files, check);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos,
			steps = inertSteps(memos);
		steps.set("runtime-surface-needs", cast compiler.ir.pipeline.IrRuntimeSurface.NEEDS_STEP.of(memos));
		var eligibility = compiler.ir.passes.enums.IrInlineEnumEligibility.STEP.of(memos);
		function edited(label:String, mainText:String, allInert:Bool, eligibilityWalked:Int):Void {
			var walks = [for (name => step in steps) name => step.walkCount],
				checked = [for (name => step in steps) name => step.checkedJoins],
				eligBefore = eligibility.walkCount;
			files.set("Main.hx", mainText);
			session.update("Main.hx", mainText);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			if (allInert) {
				for (name => step in steps) {
					var walked = step.walkCount - (walks.get(name) ?? 0),
						compared = step.checkedJoins - (checked.get(name) ?? 0);
					if (!check && walked != 0)
						throw '$label: $name walked $walked times, expected 0';
					if (check && (walked != 1 || compared != 1))
						throw '$label, checked: $name walked $walked times and compared $compared times, expected 1 and 1';
				}
			} else if (eligibility.walkCount - eligBefore != eligibilityWalked)
				throw '$label${check ? ", checked" : ""}: inline-enum-eligibility decided ${eligibility.walkCount - eligBefore} times, expected $eligibilityWalked';
		}
		var withBonus = StringTools.replace(mainSource, "new Shapes().get()",
			"new Shapes().get() + new Shapes().bonus()"),
			withTake = StringTools.replace(mainSource, "new Shapes().get()",
				"new Shapes().get() + new Shapes().take(Shapes.Shape.Dot)");
		edited("an inert method becomes live", withBonus, true, 0);
		edited("an inert method becomes dead", mainSource, true, 0);
		edited("the inert method becomes live again", withBonus, true, 0);
		edited("a method naming an enum becomes live", withTake, false, 1);
		edited("the method naming an enum becomes dead", mainSource, false, 1);
	}

	/**
	 * On-demand IR generation from the reachability walk (`LIVE_PRUNING.md`, slice 5):
	 * - Unreached functions in loaded modules (`Used.three`, `Spare.run`, `Spare.helper`) are never lowered to IR on cold builds
	 *   (`ir == null && irDeferred == true`, `demandSkipped > 0`), in both session and one-shot builds, with byte-identical output.
	 * - A warm body edit to a reached function lowers only that function (`demandLowered == 1`) while keeping unreached functions
	 *   deferred.
	 * - A warm edit that newly calls a deferred function (`Used.three`) lowers it on demand from its kept `TypedBody` without
	 *   retyping `Used.three` and matches a fresh build byte-for-byte.
	 * - On a live build (`livePatching = true`), unreached functions remain deferred on cold, and flipping one live patches without
	 *   reloading.
	 */
	static function demandIrGeneration(check:Bool):Void {
		var files = initialSources(),
			session = newCompiler(files, check),
			coldBytes = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (session.state.lastBuild.demandSkipped <= 0 || session.state.lastBuild.demandLowered <= 0)
			throw 'demand-ir${check ? ", checked" : ""}: expected positive demandSkipped/demandLowered on cold build';
		var usedMod = session.state.modules.get("Used");
		if (usedMod == null)
			throw "demand-ir: Used module missing after cold build";
		var threeUnit = usedMod.units.get("Used.three");
		if (threeUnit == null || threeUnit.ir != null || !threeUnit.irDeferred || threeUnit.typed == null)
			throw 'demand-ir${check ? ", checked" : ""}: unreached Used.three should remain deferred without IR';
		var oneUnit = usedMod.units.get("Used.one");
		if (oneUnit == null || oneUnit.ir == null || oneUnit.irDeferred)
			throw 'demand-ir${check ? ", checked" : ""}: reached Used.one should have IR and not be deferred';

		// One-shot build (`keepSession: false`) also skips unreached functions and produces byte-identical output.
		var oneShot = new Compiler("stdlib");
		oneShot.livePatching = false;
		oneShot.developmentMetadata = false;
		oneShot.options = new CompileOptions({inlining: false, keepSession: false, verifyIr: true});
		oneShot.addSourceRoot("stdlib");
		for (path => text in files)
			oneShot.update(path, text);
		var oneShotBytes = oneShot.compile("Main", null, false).artifact.hashLink().hashLinkBytes().toBytes();
		if (oneShot.state.lastBuild.demandSkipped <= 0)
			throw "demand-ir: one-shot build should skip unreached functions";
		if (coldBytes.compare(oneShotBytes) != 0)
			throw "demand-ir: session build bytes differ from one-shot build bytes";

		// Warm body edit to a reached function lowers only that function and keeps Used.three deferred.
		var editedUsed = StringTools.replace(usedSource, "one():Int return 1;", "one():Int return 9;");
		files.set("Used.hx", editedUsed);
		session.update("Used.hx", editedUsed);
		var bodyResult = session.compile("Main"),
			bodyBytes = bodyResult.artifact.hashLink().hashLinkBytes().toBytes();
		if (bodyResult.metrics.regeneratedFunctions != 1 || session.state.lastBuild.demandLowered > 2)
			throw 'demand-ir${check ? ", checked" : ""}: warm body edit regenerated ${bodyResult.metrics.regeneratedFunctions} and lowered ${session.state.lastBuild.demandLowered} functions';
		var usedAfterBody = session.state.modules.get("Used");
		var threeAfterBody = usedAfterBody == null ? null : usedAfterBody.units.get("Used.three");
		if (threeAfterBody == null || threeAfterBody.ir != null || !threeAfterBody.irDeferred)
			throw 'demand-ir${check ? ", checked" : ""}: warm body edit should keep Used.three deferred';
		var freshBody = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (bodyBytes.compare(freshBody) != 0)
			throw 'demand-ir${check ? ", checked" : ""}: warm body edit differs from fresh build';

		// Warm edit reaching deferred Used.three lowers it on demand with 0 retyping of Used.three.
		var callThree = StringTools.replace(mainSource, "Used.two();", "Used.two() + Used.three();");
		files.set("Main.hx", callThree);
		session.update("Main.hx", callThree);
		var reachResult = session.compile("Main"),
			reachBytes = reachResult.artifact.hashLink().hashLinkBytes().toBytes();
		if (reachResult.metrics.retypedFunctions != 1)
			throw 'demand-ir${check ? ", checked" : ""}: reaching deferred Used.three retyped ${reachResult.metrics.retypedFunctions} functions, expected 1 (Main.main only)';
		var usedAfterReach = session.state.modules.get("Used");
		var threeAfterReach = usedAfterReach == null ? null : usedAfterReach.units.get("Used.three");
		if (threeAfterReach == null || threeAfterReach.ir == null || threeAfterReach.irDeferred)
			throw 'demand-ir${check ? ", checked" : ""}: Used.three should now have IR and no longer be deferred';
		var freshReach = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (reachBytes.compare(freshReach) != 0)
			throw 'demand-ir${check ? ", checked" : ""}: reaching deferred function differs from fresh build';

		// Live build keeps unreached functions deferred on cold and patches cleanly when one becomes live.
		var liveFiles = initialSources(), live = new Compiler("stdlib");
		live.livePatching = true;
		live.developmentMetadata = false;
		live.options = new CompileOptions({inlining: false, checkReuse: check, verifyIr: true});
		live.addSourceRoot("stdlib");
		for (path => text in liveFiles)
			live.update(path, text);
		live.compile("Main");
		if (live.state.lastBuild.demandSkipped <= 0)
			throw 'demand-ir live${check ? ", checked" : ""}: live cold build should skip unreached functions';
		var liveUsed = live.state.modules.get("Used");
		var liveThree = liveUsed == null ? null : liveUsed.units.get("Used.three");
		if (liveThree == null || liveThree.ir != null || !liveThree.irDeferred)
			throw 'demand-ir live${check ? ", checked" : ""}: live cold build should keep Used.three deferred';
		var liveCallThree = StringTools.replace(mainSource, "Used.two();", "Used.two() + Used.three();");
		liveFiles.set("Main.hx", liveCallThree);
		live.update("Main.hx", liveCallThree);
		var liveReach = live.compile("Main");
		if (liveReach.requiresReload)
			throw 'demand-ir live${check ? ", checked" : ""}: reaching deferred Used.three must patch, not reload';
		var liveUsedAfter = live.state.modules.get("Used");
		var liveThreeAfter = liveUsedAfter == null ? null : liveUsedAfter.units.get("Used.three");
		if (liveThreeAfter == null || liveThreeAfter.ir == null || liveThreeAfter.irDeferred)
			throw 'demand-ir live${check ? ", checked" : ""}: live edit reaching Used.three should lower it';

		// Settled lazy query-store restart with a declaration-stubbed deferred method: an unconstructed class whose `toString()`
		// is reached via `Std.string` and calls an unreached method (`detail()`) persists `detail` as `irDeferred = true` without
		// IR. Restarting unchanged from the saved query store must still synthesize `detail`'s declaration stub (instead of
		// skipping `IrDemandWalk` and dropping the stub) so IR verification passes and output is byte-identical.
		var stubFiles = [
			"Ghost.hx"
				=> "class Ghost {\n\tpublic function new() {}\n\tpublic function detail():String return \"ghost\";\n\tpublic function toString():String return detail();\n}\n"
				+ "class GhostSub extends Ghost {\n\toverride public function detail():String return \"sub\";\n}\n",
			"Main.hx"
				=> "class Main {\n\tstatic function unused(g:Ghost):Int return g == null ? 0 : 1;\n\tstatic function main():Int { var x:Dynamic = 1; return '$x'.byteLength(); }\n}\n"
		];
		var stubCold = newCompiler(stubFiles, check);
		var stubColdBytes = stubCold.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var ghostMod = stubCold.state.modules.get("Ghost");
		var detailUnit = ghostMod == null ? null : ghostMod.units.get("Ghost.detail");
		if (detailUnit == null || detailUnit.ir != null || !detailUnit.irDeferred)
			throw 'demand-ir stub restart${check ? ", checked" : ""}: Ghost.detail should remain deferred without IR';
		var storeBytes = stubCold.state.queries.save("demand-stub-restart", true).bytes();
		var stubRestart = new Compiler("stdlib", null, null, new StoredQueries("demand-stub-restart", [storeBytes]));
		stubRestart.livePatching = false;
		stubRestart.developmentMetadata = false;
		stubRestart.options = new CompileOptions({inlining: false, checkReuse: check, verifyIr: true});
		stubRestart.addSourceRoot("stdlib");
		for (path => text in stubFiles)
			stubRestart.update(path, text);
		if (!stubRestart.storeLoaded)
			throw 'demand-ir stub restart${check ? ", checked" : ""}: query store failed to load';
		var stubRestartBytes = stubRestart.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (stubColdBytes.compare(stubRestartBytes) != 0)
			throw 'demand-ir stub restart${check ? ", checked" : ""}: restarted build differs from cold build';
	}

	/**
	 * On-demand IR generation with nested JSON wire codecs (`Array<{...}>` / `Null<Array<{...}>>`):
	 * 1. Warm edit to a nested class inside `Array<@:wire typedef>`.
	 * 2. Kept `$json:value-decode:array_...` while its `$json:value-decode:anonymous_$anon:...` element decoder is missing
	 *    from `$shared-helpers` (rebuilding still enqueues and regenerates the element decoder).
	 * 3. `UnitSelector` transitive `leftOut` when the element decoder references a foreign module, plus unit-seeded consumers
	 *    (both demand-lowered `irDeferred` units and `keepSession = false` one-shot unit consumers).
	 */
	static function wireArrayAnonymousCodec(check:Bool):Void {
		// 1. Nested class edit inside `Array<@:wire typedef>` in a warm session, plus kept array decoder with missing element decoder.
		var nestedSource = "class WireNested {\n\tpublic var x:Int = 1;\n\tpublic function new() {}\n}\n";
		var itemSource = "@:wire\ntypedef WireItem = {\n\tvar n:WireNested;\n\tvar b:String;\n}\n";
		var mainWireSource = "import std.wire.JsonWire;\n"
			+ "class Main {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar items:Array<WireItem> = [{n: new WireNested(), b: \"x\"}];\n"
			+ "\t\tvar s = JsonWire.encode(items);\n"
			+ "\t\treturn switch JsonWire.decode<Array<WireItem>>(s) { case Ok(d): d.length + d[0].n.x; case Err(_): 0; };\n"
			+ "\t}\n"
			+ "}\n";
		var files:Map<String, String> = [
			"WireNested.hx" => nestedSource,
			"WireItem.hx" => itemSource,
			"Main.hx" => mainWireSource
		];
		var session = newCompiler(files, check);
		session.compile("Main");

		var editedNested = StringTools.replace(nestedSource, "public var x:Int = 1;",
			"public var x:Int = 1;\n\tpublic var y:Int = 2;");
		files.set("WireNested.hx", editedNested);
		session.update("WireNested.hx", editedNested);
		var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (warm.compare(fresh) != 0)
			throw 'wire-array-anon${check ? ", checked" : ""}: warm edit (nested class field) differs from fresh';

		// Directly exercise `WireCodecGenerator.enqueueDecodeChildren`: keep `$json:value-decode:array_...` in
		// `$shared-helpers` while removing `$json:value-decode:anonymous_$anon:...` (as occurs on a partial helper
		// restore or `DemandBodiesNeeded` retry), then retype `Main` and verify IR generation + verification succeed.
		var shared = session.state.modules.get(compiler.modules.SharedHelperModule.NAME);
		if (shared == null)
			throw 'wire-array-anon${check ? ", checked" : ""}: missing shared helper module';
		var removedAnon = 0, keptArray = 0;
		for (name in [for (key in shared.units.all.keys()) key]) {
			if (StringTools.startsWith(name, "$json:value-decode:anonymous_")) {
				shared.units.removeFunction(name);
				removedAnon++;
			} else if (StringTools.startsWith(name, "$json:value-decode:array_")) {
				keptArray++;
			}
		}
		if (removedAnon == 0 || keptArray == 0)
			throw 'wire-array-anon${check ? ", checked" : ""}: expected array ($keptArray) and anonymous ($removedAnon) decoders';
		var editedMain = StringTools.replace(mainWireSource, "d.length + d[0].n.x", "d.length + d[0].n.x + 0");
		files.set("Main.hx", editedMain);
		session.update("Main.hx", editedMain);
		var recovered = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var freshRecovered = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (recovered.compare(freshRecovered) != 0)
			throw 'wire-array-anon${check ? ", checked" : ""}: kept array decoder recovery differs from fresh';

		// 2. `UnitSelector` transitive `leftOut` when an anonymous element decoder references a foreign module.
		var foreignSource = "class ForeignRec {\n\tpublic var k:Int = 7;\n\tpublic function new() {}\n}\n";
		var libForeignSource = "import std.wire.JsonWire;\n"
			+ "@:wire\ntypedef LibItemF = {\n\tvar f:ForeignRec;\n\tvar tag:String;\n}\n"
			+ "class LibHolderF {\n\tpublic var items:Null<Array<LibItemF>> = null;\n\tpublic function new() {}\n}\n"
			+ "class LibApiF {\n"
			+ "\tpublic static function roundTrip():Int {\n"
			+ "\t\tvar h = new LibHolderF();\n"
			+ "\t\th.items = [{f: new ForeignRec(), tag: \"ok\"}];\n"
			+ "\t\tvar s = JsonWire.encode(h);\n"
			+ "\t\treturn switch JsonWire.decode<LibHolderF>(s) { case Ok(d): d.items == null ? 0 : d.items[0].f.k; case Err(_): 0; };\n"
			+ "\t}\n"
			+ "}\n";
		var appForeignSource = "import std.wire.JsonWire;\n"
			+ "class AppHolderF {\n\tpublic var items:Null<Array<LibApiF.LibItemF>> = null;\n\tpublic function new() {}\n}\n"
			+ "class Main {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar h = new AppHolderF();\n"
			+ "\t\th.items = [{f: new ForeignRec(), tag: \"app\"}];\n"
			+ "\t\tvar s = JsonWire.encode(h);\n"
			+ "\t\tvar app = switch JsonWire.decode<AppHolderF>(s) { case Ok(d): d.items == null ? 0 : d.items[0].f.k; case Err(_): 0; };\n"
			+ "\t\treturn LibApiF.roundTrip() + app;\n"
			+ "\t}\n"
			+ "}\n";
		var unitFiles:Map<String, String> = [
			"ForeignRec.hx" => foreignSource,
			"LibApiF.hx" => libForeignSource,
			"Main.hx" => appForeignSource
		];
		var producer = newCompiler(unitFiles, false);
		producer.compile("Main");
		var sel = new compiler.modules.UnitSelector(producer.state).select(mod -> mod.name
			== compiler.modules.SharedHelperModule.NAME || mod.name == "LibApiF",
			mod -> mod.source.isStandardLibrarySource);
		for (id in sel.functions.keys()) {
			var name = compiler.ir.IrSymbol.at(id).name;
			if (StringTools.startsWith(name, "$json:value-decode:array_"))
				throw 'wire-array-anon: UnitSelector saved "$name" while its foreign element decoder was left out';
		}
		var foreignUnit = compiler.modules.CompilationUnitBuilder.capture(producer.state, {
			unitName: "lib-wire-foreign",
			compilerVersion: "test",
			targetProfileKey: "hl",
			optionsKey: producer.options.key(),
			dependencyInterfaces: [],
			moduleFilter: mod -> mod.name == "LibApiF",
			dependsOn: mod -> mod.source.isStandardLibrarySource
		});
		var consumer = new Compiler("stdlib", null, null,
			compiler.modules.CompilationUnitLoader.seed([foreignUnit], true));
		consumer.livePatching = false;
		consumer.developmentMetadata = false;
		consumer.options = new CompileOptions({inlining: false, checkReuse: check, verifyIr: true});
		consumer.addSourceRoot("stdlib");
		for (path => text in unitFiles)
			consumer.update(path, text);
		var consumerBytes = consumer.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var freshUnitBytes = newCompiler(unitFiles,
			false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (consumerBytes.compare(freshUnitBytes) != 0)
			throw 'wire-array-anon${check ? ", checked" : ""}: unit-seeded build differs from fresh';

		if (check)
			return;

		// 3. Demand-lowered unit capture (unreached decoder deferred) + eager unit capture with `keepSession = false` (one-shot).
		var libSource = "import std.wire.JsonWire;\n"
			+ "@:wire\ntypedef LibItem = {\n\tvar a:Int;\n\tvar b:String;\n}\n"
			+ "class LibHolder {\n\tpublic var items:Null<Array<LibItem>> = null;\n\tpublic function new() {}\n}\n"
			+ "class LibApi {\n"
			+ "\tpublic static function encodeOnly():String {\n"
			+ "\t\tvar h = new LibHolder();\n"
			+ "\t\th.items = [{a: 7, b: \"ok\"}];\n"
			+ "\t\treturn JsonWire.encode(h);\n"
			+ "\t}\n"
			+ "\tpublic static function roundTrip():Int {\n"
			+ "\t\tvar s = encodeOnly();\n"
			+ "\t\treturn switch JsonWire.decode<LibHolder>(s) { case Ok(d): d.items == null ? 0 : d.items[0].a; case Err(_): 0; };\n"
			+ "\t}\n"
			+ "}\n";
		var appMainSource = "import std.wire.JsonWire;\n"
			+ "class AppHolder {\n\tpublic var items:Null<Array<LibApi.LibItem>> = null;\n\tpublic function new() {}\n}\n"
			+ "class Main {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar h = new AppHolder();\n"
			+ "\t\th.items = [{a: 9, b: \"app\"}];\n"
			+ "\t\tvar s = JsonWire.encode(h);\n"
			+ "\t\treturn switch JsonWire.decode<AppHolder>(s) { case Ok(d): d.items == null ? 0 : d.items[0].a; case Err(_): 0; };\n"
			+ "\t}\n"
			+ "}\n";
		var demandProd = newCompiler([
			"LibApi.hx" => libSource,
			"Main.hx" => "class Main { public static function main():Int return LibApi.encodeOnly().byteLength(); }\n"
		], false);
		demandProd.compile("Main");
		var demandUnit = compiler.modules.CompilationUnitBuilder.capture(demandProd.state, {
			unitName: "lib-wire-demand",
			compilerVersion: "test",
			targetProfileKey: "hl",
			optionsKey: demandProd.options.key(),
			dependencyInterfaces: [],
			moduleFilter: mod -> mod.name == "LibApi",
			dependsOn: mod -> mod.source.isStandardLibrarySource
		});
		var demandConsumer = new Compiler("stdlib", null, null,
			compiler.modules.CompilationUnitLoader.seed([demandUnit], true));
		demandConsumer.livePatching = false;
		demandConsumer.developmentMetadata = false;
		demandConsumer.options = new CompileOptions({inlining: false, verifyIr: true});
		demandConsumer.addSourceRoot("stdlib");
		demandConsumer.update("LibApi.hx", libSource);
		demandConsumer.update("Main.hx", appMainSource);
		demandConsumer.compile("Main");

		var eagerProd = new Compiler("stdlib");
		eagerProd.livePatching = false;
		eagerProd.developmentMetadata = false;
		eagerProd.options = new CompileOptions({inlining: false, verifyIr: true});
		eagerProd.addSourceRoot("stdlib");
		var stdUnit:Null<compiler.modules.CompilationUnitArtifact> = null,
			libUnit:Null<compiler.modules.CompilationUnitArtifact> = null;
		eagerProd.savesUnitsAfterTables = state -> {
			stdUnit = compiler.modules.CompilationUnitBuilder.capture(state, {
				unitName: "stdlib",
				compilerVersion: "test",
				targetProfileKey: "hl",
				optionsKey: eagerProd.options.key(),
				dependencyInterfaces: [],
				moduleFilter: compiler.modules.CompilationUnitBuilder.stdlibFilter(),
				dependsOn: _ -> false
			});
			libUnit = compiler.modules.CompilationUnitBuilder.capture(state, {
				unitName: "lib-wire",
				compilerVersion: "test",
				targetProfileKey: "hl",
				optionsKey: eagerProd.options.key(),
				dependencyInterfaces: [],
				moduleFilter: mod -> mod.name == "LibApi",
				dependsOn: mod -> mod.source.isStandardLibrarySource
			});
		};
		eagerProd.update("LibApi.hx", libSource);
		eagerProd.update("Main.hx", "class Main { public static function main():Int return LibApi.roundTrip(); }\n");
		eagerProd.compile("Main");
		if (stdUnit == null || libUnit == null)
			throw "wire-array-anon: eager compilation units were not captured";
		var oneShotConsumer = new Compiler("stdlib", null, null,
			compiler.modules.CompilationUnitLoader.seed([stdUnit, libUnit], true));
		oneShotConsumer.livePatching = false;
		oneShotConsumer.developmentMetadata = false;
		oneShotConsumer.options = new CompileOptions({inlining: false, keepSession: false, verifyIr: true});
		oneShotConsumer.addSourceRoot("stdlib");
		oneShotConsumer.update("LibApi.hx", libSource);
		oneShotConsumer.update("Main.hx", appMainSource);
		oneShotConsumer.compile("Main", null, false);
	}

	/**
	 * With inlining enabled, `inliner-components` is key-indexed and preserves its non-singleton SCC map across leaf liveness
	 * flips without running full Tarjan, while introducing mutual recursion triggers a fresh Tarjan run.
	 */
	static function inlinerComponentsFlip(check:Bool):Void {
		function newInliningCompiler(files:Map<String, String>, checkReuse:Bool):Compiler {
			var session = new Compiler("stdlib");
			session.livePatching = false;
			session.developmentMetadata = false;
			session.options = new CompileOptions({inlining: true, checkReuse: checkReuse, verifyIr: true});
			session.addSourceRoot("stdlib");
			for (path => text in files)
				session.update(path, text);
			return session;
		}
		var files = initialSources(), session = newInliningCompiler(files, check);
		session.compile("Main");
		var inlining = session.sessionScope.stageMemos.inliner();
		function edited(label:String, path:String, text:String, expectedTarjan:Int):Void {
			var before = inlining.tarjanRuns;
			files.set(path, text);
			session.update(path, text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newInliningCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw 'inliner-components, $label: the warm module differs from a fresh one';
			if (inlining.tarjanRuns - before != expectedTarjan)
				throw 'inliner-components, $label${check ? ", checked" : ""}: ran full Tarjan ${inlining.tarjanRuns - before} times, expected $expectedTarjan';
		}
		edited("leaf becomes live", "Main.hx",
			StringTools.replace(mainSource, "Used.two();", "Used.two() + Used.three();"), 0);
		edited("leaf becomes dead", "Main.hx",
			StringTools.replace(mainSource, " + Used.two()", ""), 0);
		edited("restore baseline", "Main.hx", mainSource, 0);
		// Mutual recursion between Used.one and Used.two merges them into a new multi-node SCC.
		edited("mutual recursion forms SCC", "Used.hx",
			"class Used { public static function one(n:Int = 1):Int return n <= 0 ? 1 : two(n - 1); "
			+ "public static function two(n:Int = 1):Int return n <= 0 ? 2 : one(n - 1); "
			+ "public static function three():Int return 3; }", 1);
	}

	/**
	 * An inline constant that moves, or takes another value, is typed again by the code that reads it and takes nothing out of the
	 * program: the mark of the program's units holds. One nothing reads any more leaves, and the mark is made afresh.
	 */
	static function unitsMarkHoldsConstants(check:Bool):Void {
		function limits(above:String, value:Int, read:String):String
			return 'class Limits {\n$above\tstatic inline final BASE = $value;\n\tpublic static inline final LIMIT = BASE + 1;\n'
				+ '\tpublic static function of(n:Int):Int return n > 0 ? of(n - 1) : $read;\n}\n';
		var files = [
			"Limits.hx" => limits("", 4, "LIMIT"),
			"Main.hx" => "class Main { static function main():Int return Limits.of(2); }"
		],
			session = newCompiler(files, check);
		session.compile("Main");
		var scope = session.sessionScope;
		function edited(label:String, text:String, exit:Int, holds:Bool):Void {
			var before = scope.programUnits?.givers;
			files.set("Limits.hx", text);
			session.update("Limits.hx", text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main");
			if (warm.compare(fresh.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
				throw 'constants, $label: the warm module differs from a fresh one';
			if (GeneratedProgramRunner.exitCode(fresh) != exit)
				throw 'constants, $label: the program does not return $exit';
			if (before == null || (scope.programUnits?.givers == before) != holds)
				throw 'constants, $label${check ? ", checked" : ""}: the mark was ${holds ? "made afresh" : "kept"}';
		}
		edited("moved", limits("\t// a comment\n", 4, "LIMIT"), 5, true);
		edited("another value", limits("\t// a comment\n", 6, "LIMIT"), 7, true);
		edited("moved, nothing reads them", limits("", 6, "3"), 3, false);
	}

	/**
	 * A declaration of a class the program creates changes: the mark of the program's units, which records what each created class's
	 * declaration gave first (`ProgramUnits.declare`), holds while the declaration still gives it, prunes non-giver removed methods
	 * and initializers incrementally (`Extended`), and is made afresh when a base or specialization is gone. Each warm module is a
	 * fresh build's, and checking reuse marks afresh and compares.
	 */
	static function unitsMarkHolds(check:Bool):Void {
		var base = "class Base { public function new() {} public function name():Int return 3; }",
			plain = "class Item extends Base { public var x:Int; public function new(x:Int) { super(); this.x = x; } "
				+ "public function twice():Int return x * 2; }",
			files = [
				"Base.hx" => base,
				"Item.hx" => plain,
				"Main.hx"
					=> "class Main { static function main():Int { var item = new Item(4); return item.twice() + item.name(); } }"
			],
			session = newCompiler(files, check);
		session.compile("Main");
		var scope = session.sessionScope;
		function edited(label:String, path:String, text:String, expected:MarkExpected):Void {
			var before = scope.programUnits?.givers;
			files.set(path, text);
			session.update(path, text);
			var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
				fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm.compare(fresh) != 0)
				throw '$label: the warm module differs from a fresh one';
			var after = scope.programUnits?.givers;
			if (before == null || after == null)
				throw '$label: the mark holds no record of what gave each edge first';
			var made = after == before ? Same : (after.base ?? after) == (before.base ?? before) ? Extended : Afresh;
			if (made != expected)
				throw '$label${check ? ", checked" : ""}: the mark\'s record is $made, not $expected';
		}
		function item(from:String, to:String):String
			return StringTools.replace(plain, from, to);
		var noted = item("public var x:Int;", "public var x:Int; public var note:Null<String>;"),
			thrice = "return x * 2; public function thrice():Int return x * 3; }",
			main = files.get("Main.hx") ?? "";
		edited("a field", "Item.hx", noted, Same);
		edited("the field gone", "Item.hx", plain, Same);
		edited("a method", "Item.hx", item("return x * 2; }", thrice), Extended);
		// The demand walk extends its record with the added project root method, so a follow-up field edit keeps it.
		edited("a field with the method", "Item.hx",
			StringTools.replace(noted, "return x * 2; }", thrice), Same);
		edited("a second method", "Item.hx",
			StringTools.replace(noted, "return x * 2; }",
			"return x * 2; public function thrice():Int return x * 3; public function four():Int return 4; }"),
			Extended);
		edited("the first added method gone", "Item.hx",
			item("return x * 2; }", "return x * 2; public function four():Int return 4; }"), Extended);
		edited("the methods gone", "Item.hx", plain, Extended);
		edited("a static field with an initializer", "Item.hx",
			item("public var x:Int;", "public var x:Int; static var made:Int = 7;"), Extended);
		edited("a field with the static one", "Item.hx",
			item("public var x:Int;", "public var x:Int; static var made:Int = 7; public var note:Null<String>;"),
			Same);
		edited("the static fields gone", "Item.hx", plain, Extended);
		edited("a field with an initializer", "Item.hx",
			item("public var x:Int;", "public var x:Int; var made:Int = 7;"), Extended);
		edited("the initializer gone", "Item.hx",
			item("public var x:Int;", "public var x:Int; var made:Null<Int>;"), Extended);
		edited("the field without it gone", "Item.hx", plain, Same);
		// What an extension added is taken out again when what gave it first in the extension no longer does.
		files.set("Gen.hx", "class Gen { @:generic public static function twice<T>(x:T):Array<T> return [x, x]; }");
		session.update("Gen.hx", files.get("Gen.hx") ?? "");
		// `item.twice` is a call through a local, which leads nowhere by its name: nothing leaves with it.
		edited("a specialization", "Main.hx", StringTools.replace(main, "item.twice()", 'Gen.twice("a").length'),
			Extended);
		edited("a second specialization", "Main.hx",
			StringTools.replace(main, "item.twice()", 'Gen.twice("a").length + Gen.twice(1.5).length'), Extended);
		edited("the second gone", "Main.hx", StringTools.replace(main, "item.twice()", 'Gen.twice("a").length'),
			Afresh);
		edited("the first gone", "Main.hx", main, Afresh);
		edited("another base", "Item.hx",
			item("return x * 2; }", "return x * 2; public function name():Int return 5; }")
			.split(" extends Base").join("").split("super(); ").join(""), Afresh);
	}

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

/** What a warm build's mark of the program's units holds of what gave each edge first (`EdgeGivers`). */
enum MarkExpected {
	/** The last mark's record. */
	Same;

	/** The last mark's record with what the build added. */
	Extended;

	/** A record made afresh. */
	Afresh;
}

/** Whether a warm build keeps the verifier's prepared program, preparing the functions that joined and left, or prepares it again. */
enum PrepareExpected {
	Kept(joined:Int, left:Int);
	Prepared;
}

/** Whether a warm build walks again or holds the walk, whose edges the edit left the same or changed among those it followed. */
enum WalkExpected {
	Walked;
	Held;
	HeldWithEdges;
}

/** Whether a function is reached after an edit (`callsMove`). */
enum LivenessExpected {
	Live;
	Dead;
}

/** What `callsMove` moves the calls of. */
enum CalleeKind {
	/** A function of the project, the program's whatever calls it: its liveness tells what the walks over the IR found. */
	Project;

	/** A library function, the program's while something reaches it: the program's units tell what the walks before lowering found. */
	Library;

	/**
	 * A specialization of a generic function, which `Main.main` calls in another specialization too: the name of the call stays, so
	 * the demand walk is kept, and the program's units tell whether a unit still asks for it.
	 */
	Specialization;
}
