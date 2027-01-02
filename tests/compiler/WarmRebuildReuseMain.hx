using compiler.compilation.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches;
import compiler.core.Symbol.SymbolTable;
import compiler.driver.SessionMemoryReport;
import compiler.ir.IrSymbol;
import compiler.query.QueryMemoryClass;
import compiler.semantic.DeclarationFacts.FactAspect;
import runtime.NumberText;
import runtime.ValueText;

/**
 * A plain build in a reused compiler session gives the bytes of a fresh build of the same sources, and when nothing the IR pipeline
 * reads changed it does so without running a pass or lowering a function (`metrics.reuse`).
 *
 * The program has a generic class (`Box`), an enum (`Shape`), an enum abstract (`Level`), a library module and a user of them. Every scenario compiles it once,
 * applies an edit in the same session, compiles again, and compares the module with a fresh compiler's. An edit that changes the
 * program must not report a reused module; a build with no edit must. A compile that checks its reuse also assembles the reused result again
 * and compared inside the compiler, which throws on a difference.
 */
class WarmRebuildReuseMain {
	static final boxSource =
		"class Box<T> { public var value:T; public var spare:Int = 0; public function new(value:T) this.value = value; public function get():T return value; }";
	static final shapeSource = "enum Shape { Circle(radius:Int); Square(side:Int); }";
	static final levelSource = "enum abstract Level(Int) to Int { var Low = 1; var High = 2; }";

	/** `step` is recursive so it is not inlined into `of` or `main`: a function nothing reaches is not in the module, and the scenarios below edit functions that are. */
	static final areaSource =
		"class Area { public static function of(shape:Shape):Int return step(shape, 0); static function step(shape:Shape, n:Int):Int return n > 0 ? step(shape, n - 1) : switch shape { case Circle(radius): 3 * radius * radius; case Square(side): side * side; }; }";

	static final libSource =
		"class Lib { public static function add(a:Int, b:Int):Int return a + b; public static function name():String return \"lib\"; public static function boxed():Int return new Box<Int>(3).get(); }";

	/**
	 * Field initializers register anonymous types (`{}`) when they are typed, which a warm build does not do again for an unchanged
	 * class. A static initializer is the only caller of a specialization (`Ops.first` for `Float`), which a warm build that keeps the
	 * class keeps with it.
	 */
	static final configSource =
		"class Config { public static var empty:Dynamic = {}; public static var ratio:Float = Ops.first([0.5]); public var data:Dynamic = {a: 1}; public function new() {} }";

	/** An anonymous type that only an optional parameter's element type names, which no body constructs. */
	static final encoderSource =
		"class Encoder { public static function encode(value:Int, ?sections:Array<{tag:Int, name:String}>):Int return sections == null ? value : value + sections.length; }";

	/**
	 * An abstract member nothing calls is typed to be checked, and the structural iterator it returns is not part of the program:
	 * a warm build that does not check it again lists the anonymous types a fresh one does.
	 */
	static final trailSource =
		"enum Step { Walk(n:Int); Stop; } abstract Trail(Array<Step>) from Array<Step> { public static function size(steps:Array<Step>):Int return steps.length; public function iterator():Iterator<Step> return this.iterator(); }";

	/**
	 * Bodies another module reads: an inline function expands in its caller, with the private functions it calls, and a generic
	 * function is specialized for its caller. Editing only a private helper behind them must change the caller as a fresh build does.
	 */
	static final opsSource =
		"class Ops { public static inline function twice(x:Int):Int return step(x) * 2 + bump(x); static inline function step(x:Int):Int return x + 1; static function bump(x:Int):Int return x + 3; public static function first<T>(xs:Array<T>):T return pick(xs); static function pick<T>(xs:Array<T>):T return xs[0]; }";

	/** The only caller of a specialization (`Ops.first` for `Array<Int>`), in a module that can leave the program and come back. */
	static final pairsSource = "class Pairs { public static function count():Int return Ops.first([[1, 2]]).length; }";

	/**
	 * Interfaces that become classes (`Source`, a type of the module `Pass`): a reader that only holds a `Source` and passes it on
	 * names the type without reading its members, yet holds it as another representation once it is a class.
	 */
	static final passSource =
		"interface Pass extends Source { function run():Int; } interface Source { function fact(kind:Int):Int; }";

	static final passClassSource =
		"class Pass extends Source { public function run():Int throw \"no run\"; } class Source { public function fact(kind:Int):Int throw \"no fact\"; }";

	static final factsSource =
		"import Pass; class Facts { public static function print(id:Int, source:Source):Int return source.fact(id) + 1; }";

	static final readerSource =
		"import Pass; class Reader { final source:Source; public function new(pass:Null<Pass>, ?given:Source) { var from:Null<Source> = given != null ? given : pass; if (from == null) throw \"no source\"; source = from; } public function read(kind:Int):Int return Facts.print(kind, source); }";

	static final stageSource =
		"import Pass; class Stage implements Pass { public function new() {} public function fact(kind:Int):Int return kind * 2; public function run():Int return new Reader(this).read(3); }";

	static final stageClassSource =
		"import Pass; class Stage extends Pass { public function new() {} override public function fact(kind:Int):Int return kind * 2; override public function run():Int return new Reader(this).read(3); }";

	/** A function whose result is a structure named through typedefs another module declares, and a caller that names none of them. */
	static final reportSource =
		"typedef Metrics = { final count:Int; final notes:Array<String>; } typedef Report = { final metrics:Metrics; final ok:Bool; }";

	static final driverSource =
		"class Driver { public static function report():Report return {metrics: {count: 1, notes: []}, ok: true}; }";

	/**
	 * A constructor whose class has a field of an enum type: the field's reflected equality is a helper typed in the context of the
	 * constructor (its class's first method) every build, also one that keeps the constructor's body.
	 */
	static final holderSource =
		"class Holder { public final shape:Shape; public function new(shape:Shape) { if (shape == null) throw new Failure(\"no shape\"); this.shape = shape; } }";

	static final failureSource =
		"class Failure extends Exception { public function new(message:String, ?previous:Exception) super(message, previous); }";

	static final mainSource =
		"class Main { static function main():Int { var total = Lib.add(1, 2) + Lib.boxed() + Area.of(Circle(2)) + Level.High; return total == 20 && Lib.name().byteLength() == 3 && new Config().data != null && Config.empty != null && Config.ratio > 0 && Encoder.encode(0) == 0 && Trail.size([Stop]) == 1 && Ops.twice(3) > 0 && Ops.first([5, 6]) > 0 && new Holder(Square(1)).shape != null && Pairs.count() == 2 && new Stage().run() == 7 && run() ? 42 : 1; } static function run():Bool { Driver.report(); return true; } }";

	static function initialSources():Map<String, String>
		return [
			"Box.hx" => boxSource,
			"Shape.hx" => shapeSource,
			"Level.hx" => levelSource,
			"Area.hx" => areaSource,
			"Lib.hx" => libSource,
			"Config.hx" => configSource,
			"Encoder.hx" => encoderSource,
			"Trail.hx" => trailSource,
			"Ops.hx" => opsSource,
			"Pairs.hx" => pairsSource,
			"Pass.hx" => passSource,
			"Facts.hx" => factsSource,
			"Reader.hx" => readerSource,
			"Stage.hx" => stageSource,
			"Report.hx" => reportSource,
			"Driver.hx" => driverSource,
			"Holder.hx" => holderSource,
			"Failure.hx" => failureSource,
			"Main.hx" => mainSource
		];

	static function main():Void {
		var failures:Array<String> = [];
		bodyEditVisits(failures);
		retiredFunctionMemoEviction(failures);
		intFieldRangesWarmEdits(failures);
		releaseCallAndMethodEdit(failures);
		twoSizeScaling(failures);
		privateMemberEditReuseAndRollback(failures);
		privateFieldEditReuseAndRollback(failures);
		genericClassPrivateMemberReuse(failures);
		attempt(failures, "second build without an edit", true, files -> {});
		attempt(failures, "second build without an edit, checked", true, files -> {}, true);
		edit(failures, "after a body edit",
			files -> files.set("Lib.hx", libSource.replace("return a + b;", "return a + b + 0;")));
		edit(failures, "after a signature edit",
			files -> files.set("Lib.hx",
			libSource.replace("add(a:Int, b:Int)", "add(a:Int, b:Int, c:Int = 0)")));
		edit(failures, "after a new generic specialization", files -> {
			files.set("Lib.hx",
				libSource.replace("return new Box<Int>(3).get();",
				"return new Box<Int>(3).get() + new Box<String>(\"x\").get().byteLength() - 1;"));
		});
		edit(failures, "after adding a function",
			files -> files.set("Lib.hx",
			libSource.replace("public static function name()",
			"public static function extra():Int return 7; public static function name()")));
		edit(failures, "after removing a module", files -> {
			files.remove("Area.hx");
			files.set("Main.hx", mainSource.replace(" + Area.of(Circle(2))", " + 12"));
		});
		// A cold build numbers the new constant before the constants of the functions after it; a warm one extends its tables.
		edit(failures, "after a new constant in a function early in the layout",
			files -> files.set("Box.hx",
			boxSource.replace("public function get():T return value;",
			"public function get():T { spare = spare + 123456789; return value; }")));
		edit(failures,
			"after a new function before the others, which keep their indices",
			files -> {
				files.set("Area.hx",
					areaSource.replace("public static function of(",
					"public static function again(shape:Shape, n:Int):Int return n > 0 ? again(shape, n - 1) : 7; public static function of("));
				files.set("Main.hx",
					mainSource.replace("Area.of(Circle(2))", "Area.of(Circle(2)) + Area.again(Circle(1), 0) - 7"));
			}, true);
		// The static fields keep their count and types, so the tables as the metadata leaves them differ only in a global's name.
		edit(failures, "after a static field with an initializer is renamed", files -> {
			files.set("Config.hx", configSource.replace("ratio", "share"));
			files.set("Main.hx", mainSource.replace("Config.ratio", "Config.share"));
		});
		edit(failures, "after a new string constant",
			files -> files.set("Lib.hx",
			libSource.replace("return \"lib\";", "return \"lib\";"
			+ " public static function shifted():String return \"a-constant-that-shifts-the-string-table\";")));
		// A reader's copy of an enum abstract's value is located where it reads it, so moving the abstract, down its file or along a
		// line, changes nothing the module holds: it is reused, and equals a fresh build's.
		for (check in [false, true]) {
			var checked = check ? ", checked" : "";
			attempt(failures, "after an enum abstract moved down its file" + checked, true,
				files -> files.set("Level.hx", "\n\n" + levelSource), check);
			attempt(failures, "after an enum abstract value moved along its line" + checked, true,
				files -> files.set("Level.hx",
				levelSource.replace("var High", "/* the higher level */ var High")),
				check);
		}
		edit(failures, "after an edit of a private inline function an inline function expands into",
			files -> files.set("Ops.hx", opsSource.replace("return x + 1;", "return x + 2;")));
		edit(failures, "after an edit of a private function an inline function calls",
			files -> files.set("Ops.hx", opsSource.replace("return x + 3;", "return x + 4;")));
		// The specializations of `Ops.first` and `Ops.pick` for `Int` lose their last caller: a fresh build does not make them.
		edit(failures, "after an edit removes the last call to a generic function's specialization",
			files -> files.set("Main.hx",
			mainSource.replace("Ops.first([5, 6]) > 0", "Ops.first([\"a\"]).byteLength() > 0")));
		// The specialization goes with the last module that calls it, and is made again when that module, unchanged, comes back.
		edit(failures, "after a module that calls a specialization comes back to the program",
			files -> files.set("Main.hx", mainSource), false,
			files -> files.set("Main.hx", mainSource.replace(" && Pairs.count() == 2", "")));
		// Built as the command line builds, without the semantic index, whose refresh would type the reader's module again.
		edit(failures, "after interfaces become classes, which a reader names without reading their members", files -> {
			files.set("Pass.hx", passClassSource);
			files.set("Stage.hx", stageClassSource);
		}, false, null, false);
		edit(failures, "after an edit of a private generic function a generic function calls",
			files -> files.set("Ops.hx", opsSource.replace("return xs[0];", "return xs[xs.length - 1];")));
		edit(failures,
			"after an edit of a structure a function's result names through typedefs, which its caller does not name",
			files -> {
				files.set("Report.hx",
					reportSource.replace("final notes:Array<String>;", "final note:String;"));
				files.set("Driver.hx", driverSource.replace("notes: []", "note: \"\""));
			});
		// The constructor's callers must see the new optional argument even after a build that kept the caller's body and typed the
		// helpers of its class again.
		edit(failures, "after a signature edit of a constructor a kept constructor calls, after a body edit elsewhere",
			files -> files.set("Failure.hx",
			failureSource.replace("?previous:Exception)", "?previous:Exception, ?code:Int)")),
			false,
			files -> files.set("Lib.hx", libSource.replace("return a + b;", "return a + b + 0;")));
		liveFieldInitializer(failures);
		temporariesAfterEditAbove(failures);
		afterValidation(failures);
		afterValidationOfASignature(failures);
		typedefMovedBetweenModules(failures);
		discardedBuildsLeaveSessionValues(failures);
		linesInsertedAbove(failures);
		specializationOfAnEditedStructure(failures);
		keyPathHelpersOfAnEditedUnit(failures);
		enumInterfaceAdaptersOfAnEditedUnit(failures);
		helpersOfAnEditedDeclaration(failures);
		functionMadeGeneric(failures);
		creatorOfAGenericEnum(failures);
		genericClassCallingItsOwnMethods(failures);
		staticInitializerDropped(failures);
		memoryByKindAndScratchRelease(failures);
		packedIrPositionsAndDebugAssignments(failures);
		if (failures.length > 0)
			throw failures.join("\n");
		println("PASS: a warm plain build equals a fresh one, and reuses its module when nothing changed");
	}

	/**
	 * An edit is built in a warm session twice: as it is, and checking its reuse, which also lowers every function afresh and compares.
	 * `before` is an edit built in the session first. `indexSemantics` is the builds' (`Compiler.compile`). With `keepsIndices` every
	 * function the edit leaves alone must keep the indices it was lowered with.
	 */
	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void,
			keepsIndices:Bool = false, ?before:Map<String, String>->Void, indexSemantics:Bool = true):Void {
		attempt(failures, label, false, change, false, keepsIndices, before, indexSemantics);
		attempt(failures, label + ", checked", false, change, true, keepsIndices, before, indexSemantics);
	}

	static function attempt(failures:Array<String>, label:String, expectReuse:Bool, change:Map<String, String>->Void,
			?check:Bool = false,
			?keepsIndices:Bool = false, ?before:Map<String, String>->Void, indexSemantics:Bool = true):Void {
		try {
			var files = initialSources(), compiler = newCompiler(files);
			compiler.options = new CompileOptions({checkReuse: check});
			var first = compiler.compile("Main", null, indexSemantics);
			if (before != null)
				first = rebuild(compiler, files, before, indexSemantics);
			var warm = rebuild(compiler, files, change, indexSemantics),
				freshCompiler = newCompiler(files).withClassIdsOf(compiler),
				fresh = freshCompiler.compile("Main");
			var reuse = warm.metrics.reuse;
			// A checked build assembles the module again to compare it, so it reports the IR as the only reused part.
			var wanted = expectReuse ? (check ? "ir" : "ir+module") : null;
			if (expectReuse && reuse != wanted)
				throw 'expected reuse "$wanted" but the build reported "$reuse"';
			if (!expectReuse && reuse.startsWith("ir"))
				throw 'the build reused "$reuse" after an edit';
			if (keepsIndices && warm.metrics.movedFunctions != 0)
				throw '${warm.metrics.movedFunctions} kept functions were given other indices';
			if (!expectReuse && warm.metrics.linkedFunctions == 0)
				throw "no function was linked from the last build's lowering after an edit";
			var warmTypes = anonymousTypes(compiler),
				freshTypes = anonymousTypes(freshCompiler);
			if (warmTypes != freshTypes)
				throw 'the warm program has other anonymous types than a fresh one\nwarm:  $warmTypes\nfresh: $freshTypes';
			var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
				freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
			if (warmBytes.compare(freshBytes) != 0)
				throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			if (expectReuse && !check && warm.artifact.hashLink().module != first.artifact.hashLink().module)
				throw "a reused build did not return the earlier module";
		} catch (error:Dynamic) {
			failures.push('$label: ${ValueText.of(error)}');
		}
	}

	/**
	 * What looks at every function when one body changes (`IrStageVisits`). A stage that joins the list costs every edit the
	 * program's size: make it follow what changed. One that leaves it comes off the list here.
	 */
	static final WHOLE_IN_A_BODY_EDIT:Array<String> = [];

	static function bodyEditVisits(failures:Array<String>):Void
		try {
			for (release in [false, true]) {
				var files = initialSources(), compiler = newCompiler(files);
				if (release)
					compiler.developmentMetadata = false;
				compiler.compile("Main");
				for (round in 1...4) {
					var warm = rebuild(compiler, files,
						files -> files.set("Lib.hx",
						libSource.replace("return a + b;", 'return a + b + $round;')));
					var visits = warm.metrics.stageVisits;
					if (visits == null)
						throw 'round $round (release=$release): the build counted no visits';
					var names:Array<String> = [];
					for (place in visits.whole()) {
						var name = visits.names[place];
						if (visits.given[place] > 100 && !names.contains(name))
							names.push(name);
					}
					std.Comparison.sort(names);
					if (names.join(",") != WHOLE_IN_A_BODY_EDIT.join(","))
						throw 'round $round (release=$release): other stages than those listed looked at every function: ${names.join(", ")} (losses: ${visits.losses.join(", ")})';
					if (visits.losses.length > 0)
						throw 'round $round (release=$release): what changed was lost after ${visits.losses.join(", ")}';
				}
			}
		} catch (error:Dynamic) {
			failures.push('visits of a body edit: ${ValueText.of(error)}');
		}

	/**
	 * In release mode, a call edit that adds a call to an already-reached function keeps change tracking through inlining and
	 * post-inline prune, and activating a previously skipped function slot does not cause `sweep()` to evict unchanged stage
	 * memos when a following method addition falls back to the full stage path.
	 */
	static function releaseCallAndMethodEdit(failures:Array<String>):Void
		try {
			var files = initialSources(), compiler = newCompiler(files);
			compiler.developmentMetadata = false;
			compiler.compile("Main");
			// Warm baselines across two body edits on a non-inlined function (`Area.step`).
			for (round in 1...3)
				rebuild(compiler, files,
					files -> files.set("Area.hx",
					areaSource.replace("side * side", 'side * side + $round')));
			// Call edit: adds a call to `Lib.name()` (already reached) and transitions `Area.step` across skipped/active opcodes.
			var callEdit = rebuild(compiler, files,
				files -> files.set("Area.hx",
				areaSource.replace("side * side", "side * side + (n < 0 ? Lib.name().byteLength() : 0)")));
			var visits = callEdit.metrics.stageVisits;
			if (visits == null)
				throw "the release call edit counted no visits";
			if (visits.losses.length > 0)
				throw 'release call edit lost changes after ${visits.losses.join(", ")}';
			var freshCallCompiler = newCompiler(files).withClassIdsOf(compiler);
			freshCallCompiler.developmentMetadata = false;
			var freshCall = freshCallCompiler.compile("Main");
			if (callEdit.artifact.hashLink().hashLinkBytes().toBytes()
				.compare(freshCall.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
				throw "the release call edit module differs from a fresh build";
			// Method addition after a skipped->active transition: must keep unchanged stage memos instead of rewriting all of them.
			var methodEdit = rebuild(compiler, files,
				files -> files.set("Lib.hx",
				libSource.replace("public static function add",
				"static function unusedHelper(x:Int):Int return x + 1; public static function add")));
			var freshMethodCompiler = newCompiler(files).withClassIdsOf(compiler);
			freshMethodCompiler.developmentMetadata = false;
			var freshMethod = freshMethodCompiler.compile("Main");
			if (methodEdit.artifact.hashLink().hashLinkBytes().toBytes()
				.compare(freshMethod.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
				throw "the release method edit module differs from a fresh build";
			if (methodEdit.metrics.stageRewrites > 100)
				throw 'the release method edit rewrote ${methodEdit.metrics.stageRewrites} functions (unchanged memos were dropped)';
		} catch (error:Dynamic) {
			failures.push('release call and method edit: ${ValueText.of(error)}');
		}

	/**
	 * Two-size scaling proof (O(changed), not O(program size)): builds the same edit scenario at two program sizes (6 vs 48
	 * extra reachable modules, +252 user functions) and verifies that a settled 1-file body edit, an uncalled private static
	 * member addition, a called private static member addition, and private member removal (undo) all keep byte-identical
	 * output, zero `ProgramChange` losses, non-scaling stage rewrites, stage copies, encoded section counts, and non-scaling
	 * settled body-edit comparisons.
	 */
	static function twoSizeScaling(failures:Array<String>):Void
		try {
			function encodedSectionCount(metrics:compiler.Compiler.CompileMetrics):Int {
				var text = metrics.sectionsEncoded;
				if (text == null)
					return 0;
				return NumberText.parseIntPrefix(text.splitOnce(" ")?.before ?? text) ?? 0;
			}
			function measureSize(extraModules:Int):{
				bodyCompared:Int,
				bodyCopied:Int,
				bodyRewrites:Int,
				uncalledCopied:Int,
				uncalledRewrites:Int,
				uncalledSections:Int,
				memberCopied:Int,
				memberRewrites:Int,
				memberSections:Int,
				undoCopied:Int,
				undoRewrites:Int,
				undoSections:Int
			} {
				var targetBase = "class Target {\n"
					+ "\tpublic static function compute(n:Int):Int {\n"
					+ "\t\tif (n <= 0) return 1;\n"
					+ "\t\treturn compute(n - 1) + 2;\n"
					+ "\t}\n"
					+ "}\n";
				var files:Map<String, String> = ["Target.hx" => targetBase];
				var sumExprs:Array<String> = ["Target.compute(3)"];
				for (i in 0...extraModules) {
					var cls = 'Mod$i';
					files.set('$cls.hx', 'class $cls {\n'
						+ '\tpublic static function f0(x:Int):Int return f1(x + 1);\n'
						+ '\tstatic function f1(x:Int):Int return f2(x + 2);\n'
						+ '\tstatic function f2(x:Int):Int return f3(x + 3);\n'
						+ '\tstatic function f3(x:Int):Int return f4(x + 4);\n'
						+ '\tstatic function f4(x:Int):Int return f5(x + 5);\n'
						+ '\tstatic function f5(x:Int):Int return x <= 0 ? 1 : f5(x - 1) + $i;\n'
						+ '}\n');
					sumExprs.push('$cls.f0(1)');
				}
				files.set("Main.hx",
					'class Main {\n\tstatic function main():Int {\n\t\tvar s = ${sumExprs.join(" + ")};\n\t\treturn s > 0 ? 0 : 1;\n\t}\n}\n');
				var compiler = newCompiler(files);
				compiler.developmentMetadata = false;
				compiler.compile("Main", null, false);
				function checkBytes(label:String, result:CompileResult):Void {
					var fresh = newCompiler(files).withClassIdsOf(compiler);
					fresh.developmentMetadata = false;
					if (result.artifact.hashLink().hashLinkBytes().toBytes()
						.compare(fresh.compile("Main", null, false).artifact.hashLink().hashLinkBytes().toBytes()) != 0)
						throw 'size=$extraModules: $label bytes differ from fresh build';
				}
				function sumVisits(label:String, result:CompileResult,
						allowPipelineReuse:Bool = false):{
							compared:Int,
							copied:Int
						} {
					var visits = result.metrics.stageVisits;
					if (visits == null) {
						if (allowPipelineReuse
							&& (result.metrics.reuse == "ir" || result.metrics.reuse == "ir+module"))
							return {compared: 0, copied: 0};
						throw 'size=$extraModules: $label counted no visits';
					}
					if (visits.losses.length > 0)
						throw 'size=$extraModules: $label lost changes after ${visits.losses.join(", ")}';
					var compared = 0, copied = 0;
					for (i in 0...visits.names.length) {
						compared += visits.compared[i];
						copied += visits.copied[i];
					}
					return {compared: compared, copied: copied};
				}
				// Warm body edit #1, then settled body edit #2.
				rebuild(compiler, files,
					f -> f.set("Target.hx", targetBase.replace("+ 2;", "+ 3;")), false);
				var settledTarget = targetBase.replace("+ 2;", "+ 4;");
				var settledBody = rebuild(compiler, files, f -> f.set("Target.hx", settledTarget), false);
				checkBytes("settled body edit", settledBody);
				var bodyStats = sumVisits("settled body edit", settledBody);
				if (bodyStats.copied != 0)
					throw 'size=$extraModules: settled body edit copied ${bodyStats.copied} entries (expected 0)';
				// Uncalled private static member addition (exact Phase 3C method-edit shape).
				var demandBefore = compiler.sessionScope.demandWalkGivers,
					unitsBefore = compiler.sessionScope.programUnits?.givers;
				var uncalledEdit = rebuild(compiler, files, f -> f.set("Target.hx",
					"class Target {\n"
					+ "\tstatic function unusedGuard(x:Int):Int return x + 1;\n"
					+ "\tpublic static function compute(n:Int):Int {\n"
					+ "\t\tif (n <= 0) return 1;\n"
					+ "\t\treturn compute(n - 1) + 4;\n"
					+ "\t}\n"
					+ "}\n"), false);
				checkBytes("uncalled private member addition", uncalledEdit);
				var uncalledStats = sumVisits("uncalled private member addition", uncalledEdit, true);
				var demandAfterAdd = compiler.sessionScope.demandWalkGivers,
					unitsAfterAdd = compiler.sessionScope.programUnits?.givers;
				if (demandBefore == null || demandAfterAdd == null
					|| (demandAfterAdd.base ?? demandAfterAdd) != (demandBefore.base ?? demandBefore))
					throw 'size=$extraModules: uncalled member addition dropped demandWalkGivers';
				if (unitsBefore == null || unitsAfterAdd == null
					|| (unitsAfterAdd.base ?? unitsAfterAdd) != (unitsBefore.base ?? unitsBefore))
					throw 'size=$extraModules: uncalled member addition marked ProgramUnits afresh';
				// Remove uncalled private static member (undo back to settledTarget).
				var uncalledUndo = rebuild(compiler, files, f -> f.set("Target.hx", settledTarget), false);
				checkBytes("uncalled private member removal", uncalledUndo);
				var undoStats = sumVisits("uncalled private member removal", uncalledUndo, true);
				var demandAfterUndo = compiler.sessionScope.demandWalkGivers,
					unitsAfterUndo = compiler.sessionScope.programUnits?.givers;
				if (demandAfterUndo == null
					|| (demandAfterUndo.base ?? demandAfterUndo) != (demandBefore.base ?? demandBefore))
					throw 'size=$extraModules: uncalled member removal dropped demandWalkGivers';
				if (unitsAfterUndo == null
					|| (unitsAfterUndo.base ?? unitsAfterUndo) != (unitsBefore.base ?? unitsBefore))
					throw 'size=$extraModules: uncalled member removal marked ProgramUnits afresh';
				// Called private member addition edit (adds a new reachable private static method in Target.hx).
				var memberEdit = rebuild(compiler, files, f -> f.set("Target.hx",
					"class Target {\n"
					+ "\tstatic function helperGuard(x:Int):Int return x <= 0 ? 7 : helperGuard(x - 1) + 1;\n"
					+ "\tpublic static function compute(n:Int):Int {\n"
					+ "\t\tif (n <= 0) return 1;\n"
					+ "\t\treturn compute(n - 1) + helperGuard(n);\n"
					+ "\t}\n"
					+ "}\n"), false);
				checkBytes("member addition", memberEdit);
				var memberStats = sumVisits("member addition", memberEdit);
				// Remove called private static member (undo back to settledTarget).
				var calledUndo = rebuild(compiler, files, f -> f.set("Target.hx", settledTarget), false);
				checkBytes("called private member removal", calledUndo);
				sumVisits("called private member removal", calledUndo);
				return {
					bodyCompared: bodyStats.compared,
					bodyCopied: bodyStats.copied,
					bodyRewrites: settledBody.metrics.stageRewrites,
					uncalledCopied: uncalledStats.copied,
					uncalledRewrites: uncalledEdit.metrics.stageRewrites,
					uncalledSections: encodedSectionCount(uncalledEdit.metrics),
					memberCopied: memberStats.copied,
					memberRewrites: memberEdit.metrics.stageRewrites,
					memberSections: encodedSectionCount(memberEdit.metrics),
					undoCopied: undoStats.copied,
					undoRewrites: uncalledUndo.metrics.stageRewrites,
					undoSections: encodedSectionCount(uncalledUndo.metrics)
				};
			}
			var small = measureSize(6), large = measureSize(48);
			if (large.bodyRewrites != small.bodyRewrites)
				throw 'body edit stageRewrites scaled with program size: small=${small.bodyRewrites} large=${large.bodyRewrites}';
			if (large.bodyCompared != small.bodyCompared)
				throw 'body edit stage comparisons scaled with program size: small=${small.bodyCompared} large=${large.bodyCompared}';
			if (large.uncalledRewrites != small.uncalledRewrites)
				throw 'uncalled member addition stageRewrites scaled with program size: small=${small.uncalledRewrites} large=${large.uncalledRewrites}';
			if (large.uncalledCopied != small.uncalledCopied)
				throw 'uncalled member addition stage copies scaled with program size: small=${small.uncalledCopied} large=${large.uncalledCopied}';
			if (large.uncalledSections != small.uncalledSections)
				throw 'uncalled member addition encoded sections scaled with program size: small=${small.uncalledSections} large=${large.uncalledSections}';
			if (large.memberRewrites != small.memberRewrites)
				throw 'member addition stageRewrites scaled with program size: small=${small.memberRewrites} large=${large.memberRewrites}';
			if (large.memberCopied != small.memberCopied)
				throw 'member addition stage copies scaled with program size: small=${small.memberCopied} large=${large.memberCopied}';
			if (large.memberSections != small.memberSections)
				throw 'member addition encoded sections scaled with program size: small=${small.memberSections} large=${large.memberSections}';
			if (large.undoRewrites != small.undoRewrites)
				throw 'member removal stageRewrites scaled with program size: small=${small.undoRewrites} large=${large.undoRewrites}';
			if (large.undoCopied != small.undoCopied)
				throw 'member removal stage copies scaled with program size: small=${small.undoCopied} large=${large.undoCopied}';
			if (large.undoSections != small.undoSections)
				throw 'member removal encoded sections scaled with program size: small=${small.undoSections} large=${large.undoSections}';
		} catch (error:Dynamic) {
			failures.push('two-size scaling: ${ValueText.of(error)}');
		}

	/**
	 * Verifies Phase 3C private-member fast paths under `--check-reuse`: uncalled private static addition, called private
	 * static addition, removal (undo), type-descriptor classFields updates, and transactional rollback of
	 * `DeclarationIndex.patchClasses` after both a declaration error and a typing error.
	 */
	static function privateMemberEditReuseAndRollback(failures:Array<String>):Void
		try {
			var files = initialSources();
			// Reference `Lib.classFields()` so `Lib` has a runtime type descriptor whose `classFields` change on member edits.
			files.set("Main.hx",
				mainSource.replace("Driver.report(); return true;",
				"Driver.report(); var lib:Class<Lib> = Lib; return lib.classFields().length >= 3;"));
			var compiler = newCompiler(files);
			compiler.developmentMetadata = false;
			compiler.options = new CompileOptions({checkReuse: true});
			compiler.compile("Main");

			function checkMatchesFresh(label:String, result:CompileResult):Void {
				var fresh = newCompiler(files).withClassIdsOf(compiler);
				fresh.developmentMetadata = false;
				var expected = fresh.compile("Main");
				if (result.artifact.hashLink().hashLinkBytes().toBytes()
					.compare(expected.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
					throw '$label: warm module bytes differ from fresh cold build';
			}

			// 1. Add uncalled private static method under --check-reuse and verify DemandedBodies + ProgramUnits stay preserved.
			var demandBase = compiler.sessionScope.demandWalkGivers,
				unitsBase = compiler.sessionScope.programUnits?.givers;
			if (demandBase == null || unitsBase == null)
				throw "expected initial demandWalkGivers and programUnits.givers";
			var uncalled = rebuild(compiler, files,
				f -> f.set("Lib.hx",
				libSource.replace("public static function add",
				"static function unusedGuard(x:Int):Int return x + 1; public static function add")));
			checkMatchesFresh("uncalled private member add", uncalled);
			var demandAfterAdd = compiler.sessionScope.demandWalkGivers,
				unitsAfterAdd = compiler.sessionScope.programUnits?.givers;
			if (demandAfterAdd == null
				|| (demandAfterAdd.base ?? demandAfterAdd) != (demandBase.base ?? demandBase))
				throw "uncalled private member add dropped demandWalkGivers";
			if (unitsAfterAdd == null
				|| (unitsAfterAdd.base ?? unitsAfterAdd) != (unitsBase.base ?? unitsBase))
				throw "uncalled private member add dropped programUnits.givers";

			// 2. Add called private static method under --check-reuse.
			var called = rebuild(compiler, files,
				f -> f.set("Lib.hx",
				(libSource.replace("public static function add",
				"static function usedGuard(x:Int):Int return x + 0; public static function add"))
				.replace("return a + b;", "return usedGuard(a) + b;")));
			checkMatchesFresh("called private member add", called);

			// 3. Remove private static method (undo back to original Lib.hx) under --check-reuse and verify preservation.
			var undone = rebuild(compiler, files, f -> f.set("Lib.hx", libSource));
			checkMatchesFresh("private member removal", undone);
			var demandAfterUndo = compiler.sessionScope.demandWalkGivers,
				unitsAfterUndo = compiler.sessionScope.programUnits?.givers;
			if (demandAfterUndo == null
				|| (demandAfterUndo.base ?? demandAfterUndo) != (demandBase.base ?? demandBase))
				throw "private member removal dropped demandWalkGivers";
			if (unitsAfterUndo == null
				|| (unitsAfterUndo.base ?? unitsAfterUndo) != (unitsBase.base ?? unitsBase))
				throw "private member removal dropped programUnits.givers";

			// 4. Error rollback #1: duplicate member caught inside `DeclarationIndex.patchClasses`.
			var dupFailed = false;
			try {
				rebuild(compiler, files,
					f -> f.set("Lib.hx",
					libSource.replace("public static function add",
					"static function name():Int return 1; public static function add")));
			} catch (_:compiler.core.Diagnostic.CompileError) {
				dupFailed = true;
			}
			if (!dupFailed)
				throw "expected duplicate private member error";

			// 5. Error rollback #2: syntax error in added private member.
			var syntaxFailed = false;
			try {
				rebuild(compiler, files,
					f -> f.set("Lib.hx",
					libSource.replace("public static function add",
					"static function brokenSyntax(:Int return 1; public static function add")));
			} catch (_:compiler.core.Diagnostic.CompileError) {
				syntaxFailed = true;
			}
			if (!syntaxFailed)
				throw "expected syntax error in added private member";
			if (compiler.sessionScope.demandWalkGivers != demandAfterUndo
				|| compiler.sessionScope.programUnits?.givers != unitsAfterUndo)
				throw "syntax error did not roll back demandWalkGivers / programUnits.givers";

			// 6. Error rollback #3: body type error caught in `ProgramTyper` after `patchClasses` succeeded.
			var typeFailed = false;
			try {
				rebuild(compiler, files,
					f -> f.set("Lib.hx",
					libSource.replace("public static function add",
					"static function brokenGuard():Int return \"bad\"; public static function add")));
			} catch (_:compiler.core.Diagnostic.CompileError) {
				typeFailed = true;
			}
			if (!typeFailed)
				throw "expected type error in added private member";
			if (compiler.sessionScope.demandWalkGivers != demandAfterUndo
				|| compiler.sessionScope.programUnits?.givers != unitsAfterUndo)
				throw "type error did not roll back demandWalkGivers / programUnits.givers";

			// 7. Recovery after all failed builds: reverting or fixing must succeed cleanly under --check-reuse and match cold.
			var recovered = rebuild(compiler, files,
				f -> f.set("Lib.hx",
				libSource.replace("public static function add",
				"static function fixedGuard(x:Int):Int return x + 2; public static function add")));
			checkMatchesFresh("recovery after failed private member edits", recovered);
		} catch (error:Dynamic) {
			failures.push('private member edit reuse and rollback: ${ValueText.of(error)}');
		}

	/**
	 * Verifies per-member private field edits (static and instance, with and without initializers) on non-generic classes:
	 * byte-identical cold output under `--check-reuse`, preserved `ownerDecisionsVersion` and `ProgramUnits` givers across
	 * field add/edit/remove, and clean transactional rollback on duplicate, syntax, and type errors.
	 */
	static function privateFieldEditReuseAndRollback(failures:Array<String>):Void
		try {
			var files = initialSources();
			var compiler = newCompiler(files);
			compiler.developmentMetadata = false;
			compiler.options = new CompileOptions({checkReuse: true});
			compiler.compile("Main");

			function checkMatchesFresh(label:String, result:CompileResult):Void {
				var fresh = newCompiler(files).withClassIdsOf(compiler);
				fresh.developmentMetadata = false;
				var expected = fresh.compile("Main");
				if (result.artifact.hashLink().hashLinkBytes().toBytes()
					.compare(expected.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
					throw '$label: warm module bytes differ from fresh cold build';
			}

			var ownerVer = compiler.state.declarationFacts.ownerDecisionsVersion,
				unitsBase = compiler.sessionScope.programUnits?.givers;
			if (unitsBase == null)
				throw "expected initial programUnits.givers";

			// 1. Add private static field with initializer on Lib.
			var staticAdded = rebuild(compiler, files,
				f -> f.set("Lib.hx",
				libSource.replace("public static function add",
				"static var guardStatic:Int = 7; public static function add")));
			checkMatchesFresh("private static field add", staticAdded);
			if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
				throw "private static field add on non-generic class bumped ownerDecisionsVersion";

			// 2. Edit private static field initializer on Lib.
			var staticEdited = rebuild(compiler, files,
				f -> f.set("Lib.hx",
				libSource.replace("public static function add",
				"static var guardStatic:Int = 11; public static function add")));
			checkMatchesFresh("private static field init edit", staticEdited);
			if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
				throw "private static field init edit on non-generic class bumped ownerDecisionsVersion";

			// 3. Remove private static field (undo) and verify ProgramUnits stays preserved.
			var staticUndone = rebuild(compiler, files, f -> f.set("Lib.hx", libSource));
			checkMatchesFresh("private static field undo", staticUndone);
			if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
				throw "private static field undo on non-generic class bumped ownerDecisionsVersion";
			var unitsAfterStaticUndo = compiler.sessionScope.programUnits?.givers;
			if (unitsAfterStaticUndo == null
				|| (unitsAfterStaticUndo.base ?? unitsAfterStaticUndo) != (unitsBase.base ?? unitsBase))
				throw "private static field undo marked ProgramUnits afresh";

			// 4. Add private instance field with initializer on Config.
			var instAdded = rebuild(compiler, files,
				f -> f.set("Config.hx",
				configSource.replace("public var data:Dynamic = {a: 1};",
				"var guardInst:Int = 3; public var data:Dynamic = {a: 1};")));
			checkMatchesFresh("private instance field add", instAdded);
			if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
				throw "private instance field add on non-generic class bumped ownerDecisionsVersion";

			// 5. Edit private instance field initializer on Config.
			var instEdited = rebuild(compiler, files,
				f -> f.set("Config.hx",
				configSource.replace("public var data:Dynamic = {a: 1};",
				"var guardInst:Int = 9; public var data:Dynamic = {a: 1};")));
			checkMatchesFresh("private instance field init edit", instEdited);
			if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
				throw "private instance field init edit on non-generic class bumped ownerDecisionsVersion";

			// 6. Remove private instance field (undo) and verify ProgramUnits stays preserved.
			var instUndone = rebuild(compiler, files, f -> f.set("Config.hx", configSource));
			checkMatchesFresh("private instance field undo", instUndone);
			if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
				throw "private instance field undo on non-generic class bumped ownerDecisionsVersion";
			var unitsAfterInstUndo = compiler.sessionScope.programUnits?.givers;
			if (unitsAfterInstUndo == null
				|| (unitsAfterInstUndo.base ?? unitsAfterInstUndo) != (unitsBase.base ?? unitsBase))
				throw "private instance field undo marked ProgramUnits afresh";

			// 7. Error rollbacks: duplicate field, field initializer type error, syntax error, then clean recovery.
			for (bad in [
				{
					label: "duplicate field",
					src: configSource.replace("public var data:Dynamic = {a: 1};",
						"var data:Int = 0; public var data:Dynamic = {a: 1};")
				},
				{
					label: "field type error",
					src: configSource.replace("public var data:Dynamic = {a: 1};",
						"var badField:Int = \"nope\"; public var data:Dynamic = {a: 1};")
				},
				{
					label: "field syntax error",
					src: configSource.replace("public var data:Dynamic = {a: 1};",
						"var badField:Int = ; public var data:Dynamic = {a: 1};")
				}
			]) {
				var failed = false;
				try {
					rebuild(compiler, files, f -> f.set("Config.hx", bad.src));
				} catch (_:compiler.core.Diagnostic.CompileError) {
					failed = true;
				}
				if (!failed)
					throw 'expected ${bad.label} error';
			}
			var recovered = rebuild(compiler, files,
				f -> f.set("Config.hx",
				configSource.replace("public var data:Dynamic = {a: 1};",
				"var okField:Int = 5; public var data:Dynamic = {a: 1};")));
			checkMatchesFresh("recovery after failed private field edits", recovered);
		} catch (error:Dynamic) {
			failures.push('private field edit reuse and rollback: ${ValueText.of(error)}');
		}

	/**
	 * Verifies per-member private method and field edits (add, edit, remove, and error rollback) on both regular generic
	 * classes (`Box<T>`) and `@:generic` classes (`Cell<T>`), proving:
	 * - byte-identical cold output under both normal and `--check-reuse` builds;
	 * - `ownerDecisionsVersion` does not bump on non-type-parameter private member edits;
	 * - unrelated generic classes (`Pair<A, B>`) and their specializations are neither retyped nor regenerated;
	 * - unchanged specialized methods (e.g. `Cell<Int>.read`) are reused without regeneration on private member edits.
	 */
	static function genericClassPrivateMemberReuse(failures:Array<String>):Void {
		var boxBase =
			"class Box<T> {\n"
			+ "\tpublic var value:T;\n"
			+ "\tpublic function new(value:T) this.value = value;\n"
			+ "\tpublic function get():T return value;\n"
			+ "}\n";
		var cellBase =
			"@:generic class Cell<T> {\n"
			+ "\tpublic var item:T;\n"
			+ "\tpublic function new(item:T) this.item = item;\n"
			+ "\tpublic function read():T return item;\n"
			+ "}\n";
		var pairBase =
			"@:generic class Pair<A, B> {\n"
			+ "\tpublic var first:A;\n"
			+ "\tpublic var second:B;\n"
			+ "\tpublic function new(first:A, second:B) { this.first = first; this.second = second; }\n"
			+ "\tpublic function left():A return first;\n"
			+ "\tpublic function right():B return second;\n"
			+ "}\n";
		var mainSrc =
			"class Main {\n"
			+ "\tstatic function main():Int {\n"
			+ "\t\tvar b1 = new Box<Int>(10);\n"
			+ "\t\tvar b2 = new Box<String>(\"hi\");\n"
			+ "\t\tvar c1 = new Cell<Int>(20);\n"
			+ "\t\tvar c2 = new Cell<String>(\"ok\");\n"
			+ "\t\tvar p1 = new Pair<Int, String>(12, \"ab\");\n"
			+ "\t\tvar p2 = new Pair<Float, Bool>(1.5, true);\n"
			+ "\t\treturn b1.get() + b2.get().byteLength() + c1.read() + c2.read().byteLength() + p1.left() + p1.right().byteLength() + (p2.right() ? 1 : 0);\n"
			+ "\t}\n"
			+ "}\n";
		for (check in [false, true])
			try {
				var files:Map<String, String> = [
					"Box.hx" => boxBase,
					"Cell.hx" => cellBase,
					"Pair.hx" => pairBase,
					"Main.hx" => mainSrc
				];
				var compiler = newCompiler(files);
				compiler.developmentMetadata = false;
				compiler.options = new CompileOptions({checkReuse: check});
				compiler.compile("Main");

				var pairTypeVersion = compiler.state.modules.get("Pair")?.typeVersion ?? -1;
				var ownerVer = compiler.state.declarationFacts.ownerDecisionsVersion;

				function verifyStep(label:String, result:CompileResult, forbidCellRead:Bool = false):Void {
					var fresh = newCompiler(files).withClassIdsOf(compiler);
					fresh.developmentMetadata = false;
					var expected = fresh.compile("Main");
					if (result.artifact.hashLink().hashLinkBytes().toBytes()
						.compare(expected.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
						throw '$label (check=$check): warm module bytes differ from fresh cold build';
					if (compiler.state.declarationFacts.ownerDecisionsVersion != ownerVer)
						throw '$label (check=$check): non-T private member edit bumped ownerDecisionsVersion';
					var curPairVer = compiler.state.modules.get("Pair")?.typeVersion ?? -1;
					if (curPairVer != pairTypeVersion)
						throw '$label (check=$check): unrelated generic module Pair was retyped (typeVersion $pairTypeVersion -> $curPairVer)';
					for (name in result.regenerated) {
						if ((name.find("Pair") != null))
							throw '$label (check=$check): unrelated generic specialization $name was regenerated';
						if (forbidCellRead && (name.find("Cell") != null) && name.endsWith(".read"))
							throw '$label (check=$check): unchanged specialized method $name was regenerated';
					}
				}

				// 1. Box<T>: add private non-T method -> edit -> remove.
				verifyStep("Box private method add", rebuild(compiler, files, f -> f.set("Box.hx",
					boxBase.replace("}\n", "\tfunction helper():Int return 7;\n}\n"))));
				verifyStep("Box private method edit", rebuild(compiler, files, f -> f.set("Box.hx",
					boxBase.replace("}\n", "\tfunction helper():Int return 9;\n}\n"))));
				verifyStep("Box private method undo", rebuild(compiler, files, f -> f.set("Box.hx", boxBase)));

				// 2. Box<T>: add private non-T field with initializer -> edit -> remove.
				verifyStep("Box private field add", rebuild(compiler, files, f -> f.set("Box.hx",
					boxBase.replace("}\n", "\tvar tag:Int = 1;\n}\n"))));
				verifyStep("Box private field edit", rebuild(compiler, files, f -> f.set("Box.hx",
					boxBase.replace("}\n", "\tvar tag:Int = 2;\n}\n"))));
				verifyStep("Box private field undo", rebuild(compiler, files, f -> f.set("Box.hx", boxBase)));

				// 3. @:generic Cell<T>: add private non-T method -> edit -> remove; unchanged `read` must not regenerate.
				verifyStep("Cell private method add", rebuild(compiler, files, f -> f.set("Cell.hx",
					cellBase.replace("}\n", "\tfunction localGuard():Int return 3;\n}\n"))), true);
				verifyStep("Cell private method edit", rebuild(compiler, files, f -> f.set("Cell.hx",
					cellBase.replace("}\n", "\tfunction localGuard():Int return 4;\n}\n"))), true);
				verifyStep("Cell private method undo", rebuild(compiler, files, f -> f.set("Cell.hx", cellBase)), true);

				// 4. @:generic Cell<T>: add private non-T field with initializer -> edit -> remove; unchanged `read` must not regenerate.
				verifyStep("Cell private field add", rebuild(compiler, files, f -> f.set("Cell.hx",
					cellBase.replace("}\n", "\tvar stamp:Int = 10;\n}\n"))), true);
				verifyStep("Cell private field edit", rebuild(compiler, files, f -> f.set("Cell.hx",
					cellBase.replace("}\n", "\tvar stamp:Int = 20;\n}\n"))), true);
				verifyStep("Cell private field undo", rebuild(compiler, files, f -> f.set("Cell.hx", cellBase)), true);

				// 5. Error rollback on @:generic Cell<T> followed by clean recovery.
				var failed = false;
				try {
					rebuild(compiler, files, f -> f.set("Cell.hx",
						cellBase.replace("}\n", "\tfunction broken():Int return \"bad\";\n}\n")));
				} catch (_:compiler.core.Diagnostic.CompileError) {
					failed = true;
				}
				if (!failed)
					throw 'expected type error on Cell<T> (check=$check)';
				verifyStep("Cell recovery after error", rebuild(compiler, files, f -> f.set("Cell.hx",
					cellBase.replace("}\n", "\tfunction recovered():Int return 5;\n}\n"))), true);
			} catch (error:Dynamic) {
				failures.push('generic class private member reuse (check=$check): ${ValueText.of(error)}');
			}
	}

	/** Applies `change` to `files` and to `compiler`'s session, and builds again. */
	static function rebuild(compiler:Compiler, files:Map<String, String>, change:Map<String, String>->Void,
			indexSemantics:Bool = true):CompileResult {
		var before = [for (path in files.keys()) path];
		change(files);
		for (path => text in files)
			compiler.update(path, text);
		for (path in before)
			if (!files.exists(path))
				compiler.remove(path);
		// A session that is asked to build again registers its source roots again, which is what makes the compiler build rather than
		// return its last result.
		compiler.addSourceRoot("stdlib");
		return compiler.compile("Main", null, indexSemantics);
	}

	/**
	 * A live build of a program without static initializers, after a class another module's field initializer constructs gains an
	 * initialized field: its initializers are the field's migration alone, and the entry calls no `__init`, as there is none.
	 */
	static function liveFieldInitializer(failures:Array<String>):Void {
		try {
			var compiler = new Compiler("stdlib");
			compiler.livePatching = true;
			compiler.addSourceRoot("stdlib");
			compiler.update("model/Value.hx",
				"package model; class Value { public var kept:Int = 1; public function new() {} }");
			compiler.update("Main.hx",
				"class Holder { public var value = new model.Value(); public function new() {} }\n"
				+ "function kept(holder:Holder):Int return holder.value.kept;\n"
				+ "function holds(holder:Holder):Bool return holder.value != null;\n"
				+ "function main():Int return kept(new Holder()) + (holds(new Holder()) ? 1 : 0);");
			compiler.compile("Main");
			compiler.update("model/Value.hx",
				"package model; class Value { public var kept:Int = 1; public var changed:Int = 0; public function new() {} }");
			compiler.addSourceRoot("stdlib");
			compiler.compile("Main");
		} catch (error:Dynamic) {
			failures.push('a live build after a class gains an initialized field: ${ValueText.of(error)}');
		}
	}

	/**
	 * The temporaries the parser and the typer make (a try expression's value, a `??` or `?.` operand, a compound assignment's
	 * receiver and index, `Std.downcast`'s held value, a nullable enum's constructor test, a comprehension's item) are named
	 * within the function they are written in, so an edit above those functions in the same file leaves their IR, and their
	 * lambdas', as they were: none is generated again, a live build does not patch them, and a plain build, checked against
	 * fresh lowering, equals a fresh one.
	 */
	static function temporariesAfterEditAbove(failures:Array<String>):Void {
		var guardSource = "class Guard {\n\tpublic static function above(n:Int):Int return n + 1;\n"
			+ "\tpublic static function parse(text:String):Int { var length = try text.byteLength() catch (error:Dynamic) -1; "
			+ "var nested = () -> try length * 2 catch (error:Dynamic) 0; return length + nested(); }\n"
			+ "\tpublic static function coalesce(values:Array<Null<Int>>, box:Null<Box>):Int { var first = values[0] ?? 0; "
			+ "var size = box?.size ?? -1; var later = () -> values[1] ?? first; return first + size + later(); }\n"
			+ "\tpublic static function compound(values:Array<Int>, box:Box):Int { values[values.length - 1] += 2; "
			+ "box.size *= 3; values[0]++; return values[0] + box.size; }\n"
			+ "\tpublic static function downcast(value:Dynamic):Int { var box:Null<Box> = value is Box ? cast value : null; "
			+ "return box == null ? 0 : box.size; }\n"
			+ "\tpublic static function test(n:Int):Bool return pick(n) == Empty;\n"
			+ "\tstatic function pick(n:Int):Null<Shape> return n > 1 ? null : n > 0 ? Empty : Round(n);\n"
			+ "\tpublic static function comprehension(values:Array<Int>):Int { var sum = 0; "
			+ "for (v in [for (v in values) if (v > 0) v * 2]) sum += v; return sum; }\n}\n"
			+ "class Box {\n\tpublic var size:Int;\n\tpublic function new(size:Int) this.size = size;\n}\n"
			+ "enum Shape {\n\tRound(radius:Int);\n\tEmpty;\n}";
		var functions = ["parse", "coalesce", "compound", "downcast", "test", "comprehension"],
			edited = guardSource.replace("return n + 1;", "return n + 1 + n * 0;");
		for (live in [false, true])
			try {
				var files = [
					"Guard.hx" => guardSource,
					"Main.hx" => "import Guard; class Main { static function main():Int { var box = new Box(2); "
						+ "return Guard.above(1) + Guard.parse(\"abc\") + Guard.coalesce([null, 1], box) "
						+ "+ Guard.compound([1, 2], box) + Guard.downcast(box) + (Guard.test(0) ? 1 : 0) "
						+ "+ Guard.comprehension([1, -2, 3]); } }"
				];
				var compiler = newCompiler(files);
				compiler.livePatching = live;
				if (!live)
					compiler.options = new CompileOptions({checkReuse: true});
				compiler.compile("Main");
				var warm = rebuild(compiler, files, files -> files.set("Guard.hx", edited));
				if (warm.regenerated.indexOf("Guard.above") < 0)
					throw 'the edited function was not generated again: ${warm.regenerated}';
				for (name in warm.regenerated)
					for (kept in functions)
						if ((name.find("Guard." + kept) != null))
							throw 'an edit above the temporaries generated $name again: ${warm.regenerated}';
				if (live) {
					for (name in warm.changedFunctions)
						for (kept in functions)
							if ((name.find("Guard." + kept) != null))
								throw 'the patch carries $name';
				} else {
					var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
						freshBytes =
							newCompiler(files).withClassIdsOf(compiler).compile("Main").artifact.hashLink()
							.hashLinkBytes().toBytes();
					if (warmBytes.compare(freshBytes) != 0)
						throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				}
			} catch (error:Dynamic) {
				failures.push('an edit above functions with temporaries${live ? ", live" : ""}: ${ValueText.of(error)}');
			}
	}

	/**
	 * A validation types an unsaved edit on a copy of the state and drops it (`Compiler.validate`): what its units read is written
	 * to the session's database and undone when the validation ends, so the state reads as the last taken build left it, and the
	 * next build equals a fresh one.
	 */
	static function afterValidation(failures:Array<String>):Void {
		try {
			var files = initialSources(), compiler = newCompiler(files);
			compiler.compile("Main");
			var facts = compiler.state.declarationFacts,
				unit = facts.existing(FactAspect.Unit, "Lib.add"),
				kept = facts.unitRecord(unit),
				written = facts.writtenRevision(unit);
			if (kept == null)
				throw "Lib.add has no record";
			var validation = compiler.validate("Lib.hx",
				libSource.replace("return a + b;", "return a + b + 0;"),
				"Main");
			if (!validation.valid)
				throw "the validated edit does not type";
			// A record written or undone is marked for the store (`RecordedQueryKind.writtenAt`): none means the validation recorded nothing.
			if (facts.writtenRevision(unit) == written)
				throw "the validation did not record what the edited Lib.add read";
			if (facts.unitRecord(unit) != kept)
				throw "the state kept what a validation that was not taken recorded";
			var warm = rebuild(compiler, files, files -> files.set("Area.hx", areaSource + "\n")),
				fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
			var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
				freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
			if (warmBytes.compare(freshBytes) != 0)
				throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
		} catch (error:Dynamic) {
			failures.push('after a validation of an unsaved edit: ${ValueText.of(error)}');
		}
	}

	/**
	 * A validation prints the edited module's declarations, which give the facts what they go through (`DeclarationFacts.setDependencies`),
	 * and the rollback that ends it restores the module's prints, a written kind of the session's database (`DeclarationFacts.prints`).
	 * The next build prints the module again from the declarations the state holds, though it does not canonicalize them again, so the
	 * signature goes through the typedef it names again, and an edit of that typedef reaches what reads the signature.
	 */
	static function afterValidationOfASignature(failures:Array<String>):Void {
		try {
			var useSource =
				"import Shapes; class Use { public static function size(value:Named):Int return value.name.byteLength(); }";
			var files = [
				"Shapes.hx" => "typedef Named = {name:String}; typedef Counted = {count:Int};",
				"Use.hx" => useSource,
				"Other.hx" => "class Other { public static function one():Int return 1; }",
				"Main.hx" => "class Main { static function main():Int return Use.size({name: \"ab\"}) + Other.one(); }"
			],
				compiler = newCompiler(files);
			compiler.compile("Main");
			var facts = compiler.state.declarationFacts, signature = facts.existing(FactAspect.Signature, "Use.size");
			function goesThrough(type:String):Bool {
				var through = facts.dependenciesOf(signature), kind = facts.existing(FactAspect.TypeKind, type);
				return through != null && kind >= 0 && through.indexOf(kind) >= 0;
			}
			if (signature < 0 || !goesThrough("Named"))
				throw "Use.size does not go through the kind of Named";
			var taken = facts.prints.of("Use");
			compiler.validate("Use.hx",
				useSource.replace("(value:Named):Int return value.name.byteLength()",
				"(value:Counted):Int return value.count"), "Main");
			if (facts.prints.of("Use") != taken)
				throw "the validation left its prints of Use";
			if (!goesThrough("Counted") || !facts.prints.stale("Use"))
				throw "the validation did not print Use";
			rebuild(compiler, files, files -> files.set("Other.hx", files.get("Other.hx") + "\n"));
			if (facts.prints.stale("Use") || !goesThrough("Named") || goesThrough("Counted"))
				throw "the build after the validation left Use.size going through what the validation printed";
			var warm = rebuild(compiler, files,
				files -> files.set("Shapes.hx",
				"typedef Named = {name:String, ?extra:Int}; typedef Counted = {count:Int};")),
				fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
			var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
				freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
			if (warmBytes.compare(freshBytes) != 0)
				throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
		} catch (error:Dynamic) {
			failures.push('after a validation of a signature edit: ${ValueText.of(error)}');
		}
	}

	/**
	 * A typedef moved from one module to another in one build still goes through its shape (`FactAspect.TypeKind`), whichever of the
	 * two modules is printed first: the module it left does not take from its kind what the module it entered gave it, so an edit of
	 * the typedef after the move reaches the signature naming it.
	 */
	static function typedefMovedBetweenModules(failures:Array<String>):Void {
		for (fromFirst in [true, false])
			try {
				var named = "typedef Named = {name:String}; ",
					first = "class Aaa { public static function one():Int return 1; }",
					last = "class Zzz { public static function two():Int return 2; }";
				var files = [
					"Aaa.hx" => (fromFirst ? named : "") + first,
					"Zzz.hx" => (fromFirst ? "" : named) + last,
					"Use.hx"
						=> "import Aaa; import Zzz; class Use { public static function size(value:Named):Int return value.name.byteLength(); }",
					"Main.hx"
						=> "class Main { static function main():Int return Use.size({name: \"ab\"}) + Aaa.one() + Zzz.two(); }"
				],
					compiler = newCompiler(files);
				compiler.compile("Main");
				rebuild(compiler, files, files -> {
					files.set("Aaa.hx", (fromFirst ? "" : named) + first);
					files.set("Zzz.hx", (fromFirst ? named : "") + last);
				});
				var facts = compiler.state.declarationFacts,
					through = facts.dependenciesOf(facts.existing(FactAspect.TypeKind, "Named"));
				if (through == null || through.indexOf(facts.existing(FactAspect.Shape, "Named")) < 0)
					throw "the moved typedef's kind does not go through its shape";
				var edited = "typedef Named = {name:String, ?extra:Int}; ";
				var warm = rebuild(compiler, files, files -> files.set(fromFirst ? "Zzz.hx" : "Aaa.hx",
					edited + (fromFirst ? last : first))),
					fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('after a typedef moved ${fromFirst ? "forward" : "back"} between modules: ${ValueText.of(error)}');
			}
	}

	/**
	 * What the session scope keeps for the next build (`SessionScope`) is written in the transaction of the build that makes it, so a
	 * build that is not taken leaves the last taken build's, the same objects: an expression compiled on a copy of the state
	 * (`Compiler.compileExpressionInt`, a whole build with another entry), a build that fails to type, and a validation. The IR
	 * stages' warm caches (`IrStageMemos.registerWarmCaches`) are the last taken build's or none, never that build's. The next build then equals a
	 * fresh one, and, checked, a fresh lowering: the program purity the expression moved to its own program is undone with it.
	 */
	static function discardedBuildsLeaveSessionValues(failures:Array<String>):Void {
		for (checked in [false, true])
			try {
				discardedBuilds(checked);
			} catch (error:Dynamic) {
				failures.push('after builds that were not taken${checked ? ", checked" : ""}: ${ValueText.of(error)}');
			}
	}

	static function discardedBuilds(checked:Bool):Void {
		var files = initialSources(), compiler = newCompiler(files);
		compiler.options = new CompileOptions({checkReuse: checked});
		compiler.compile("Main");
		// A warm build, so that the values only a build after the first makes are there too.
		rebuild(compiler, files, files -> files.set("Area.hx", areaSource + "\n"));
		var taken = sessionValues(compiler), missing = [for (name => value in taken) if (value == null) name];
		std.Comparison.sort(missing);
		// A checked build keeps no registration summary, as it registers every declaration again.
		if (missing.join(",") != (checked ? "registrationSummary" : ""))
			throw 'the taken build left no ${missing.join(", ")}';
		// A checked build keeps none of the IR stages' warm caches, as it reuses none.
		var takenCaches = warmCaches(compiler);
		if (!checked)
			for (name => value in takenCaches)
				if (value == null)
					throw 'the taken build left no $name';
		var takenComputed = computedSessionCaches(compiler);
		for (name => value in takenComputed)
			if (value == null)
				throw 'the taken build left no $name';
		function check(after:String):Void {
			var now = sessionValues(compiler);
			for (name => value in taken)
				if (now.get(name) != value)
					throw '$after, the session\'s $name is not the last taken build\'s';
			// A warm cache the build that was not taken wrote or took is gone: it named that build's memos.
			var caches = warmCaches(compiler);
			for (name => value in takenCaches) {
				var cache = caches.get(name);
				if (cache != null && cache != value)
					throw '$after, the IR stages\' $name is the build\'s that was not taken';
			}
			var computed = computedSessionCaches(compiler);
			for (name => value in takenComputed) {
				var cache = computed.get(name);
				if (cache != null && cache != value)
					throw '$after, the session\'s $name is the build\'s that was not taken';
			}
		}
		// The expression's build moves the program purity every state shares to its own program: undone with it, so a checked build
		// after it finds the purity of its own program. Its uncommitted stage memos and packing queues must be dropped immediately.
		if (compiler.compileExpressionInt("Lib.add(1, 2)").artifact.hashLink().hashLinkBytes().toBytes().length == 0)
			throw "the expression compiled to nothing";
		check("after an expression compiled on a copy of the state");
		var stageMemos = compiler.sessionScope.stageMemos;
		if (stageMemos.pendingPackCount() != 0)
			throw 'after discarded expression compile, ${stageMemos.pendingPackCount()} functions remained queued in stageMemos';
		var replKey = IrSymbol.of("__repl_value").id;
		if (compiler.state.irGeneration.kept(replKey) != null)
			throw "after discarded expression compile, uncommitted __repl_value memo remained in irGeneration";
		var syntaxBroken = libSource.replace("return a + b;", "return a + ;");
		compiler.update("Lib.hx", syntaxBroken);
		var syntaxFailed = try {
			compiler.compile("Main");
			false;
		} catch (error:Dynamic) true;
		if (!syntaxFailed)
			throw "the edit with a syntax error built";
		check("after a build that failed to parse");
		if (stageMemos.pendingPackCount() != 0)
			throw 'after syntax-failed build, ${stageMemos.pendingPackCount()} functions remained queued in stageMemos';
		var broken = libSource.replace("return a + b;", "return a + \"b\";");
		compiler.update("Lib.hx", broken);
		var failed = try {
			compiler.compile("Main");
			false;
		} catch (error:Dynamic) true;
		if (!failed)
			throw "the edit that does not type built";
		check("after a build that failed");
		if (stageMemos.pendingPackCount() != 0)
			throw 'after type-failed build, ${stageMemos.pendingPackCount()} functions remained queued in stageMemos';
		compiler.validate("Lib.hx", libSource.replace("return a + b;", "return a + b + 0;"), "Main");
		check("after a validation");
		if (stageMemos.pendingPackCount() != 0)
			throw 'after validation, ${stageMemos.pendingPackCount()} functions remained queued in stageMemos';
		var warm = rebuild(compiler, files, files -> files.set("Lib.hx",
			libSource.replace("return a + b;", "return b + a;"))),
			fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
		var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
			freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
		if (warmBytes.compare(freshBytes) != 0)
			throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
	}

	/** Some of the IR stages' warm caches the session keeps for the next build (`IrStageMemos.registerWarmCaches`), by name. */
	static function warmCaches(compiler:Compiler):Map<String, Dynamic> {
		var memos = compiler.sessionScope.stageMemos;
		return [
			"entry prune" => memos.entryPruneCache.value(0),
			"static null checks" => memos.staticNullChecksCache.value(0),
			"value constructor joins" => memos.valueConstructorJoinsCache.value(0),
			"runtime surface" => memos.runtimeSurfaceCache.value(0),
			"scalar closures' run" => memos.stage("scalar-closures").lastRunState(null)
		];
	}

	/** Computed `SessionScope` caches backed by `ComputedQueryKind` (`ofState = true`): dropped on rollback if overwritten. */
	static function computedSessionCaches(compiler:Compiler):Map<String, Dynamic> {
		var scope = compiler.sessionScope;
		var reachabilityKey = scope.reachabilities.keyOf(0);
		return [
			"typeUses(Main)" => scope.typeUses.kept(SymbolTable.intern("Main").toInt()),
			"moduleGraphFacts(Main)" => scope.moduleGraphFacts.kept(compiler.state.inputs.moduleId("Main")),
			"reachability" => reachabilityKey < 0 ? null : scope.reachabilities.kept(reachabilityKey)
		];
	}

	/** The written values the session scope keeps for the next build, by name. */
	static function sessionValues(compiler:Compiler):Map<String, Dynamic> {
		var scope = compiler.sessionScope,
			hlCaches = AllBackendSessionCaches.of(scope);
		return [
			"pipelineSnapshot" => scope.pipelineSnapshot,
			"pipelineInputsCache" => scope.pipelineInputsCache,
			"registrationSummary" => scope.registrationSummary,
			"retentionCache" => scope.retentionCache,
			"hlLinkedIndices" => hlCaches == null ? null : hlCaches.hlLinkedIndices,
			"assemblySnapshot" => scope.assemblySnapshot,
			"programUnits" => scope.programUnits,
			"unitCheck" => scope.unitCheck
		];
	}

	/**
	 * Positions count from their declarations, so lines inserted above a function leave its IR as it was: it is not generated
	 * again, a live build does not patch it, and a plain build equals a fresh one. Code the inliner copied from a callee counts
	 * from the callee's declaration, so lines inserted above the callee change none of its callers. A function whose code holds its
	 * line as a value, the `haxe.PosInfos` a trace passes, is generated again, as its code changed.
	 */
	static function linesInsertedAbove(failures:Array<String>):Void {
		var movedSource = "class Moved {\n\tpublic static function above(n:Int):Int return n + 1;\n"
			+ "\tpublic static function below(n:Int):Int { var total = 0; for (i in 0...n) total += i; "
			+ "var add = (x:Int) -> x + total; return add(n) + new Callee(n).value; }\n"
			+ "\tpublic static function traced(n:Int):Int { trace(\"traced\"); return n; }\n}";
		var calleeSource =
			"class Callee {\n\tpublic final value:Int;\n\tpublic function new(value:Int) this.value = value * 2;\n}";
		var userSource =
			"class User { public static function use(n:Int):Int return new Callee(n).value + Held.LIMIT + new Held<Int>().next(n); }";
		var heldSource =
			"class Held<T> {\n\tpublic static inline final LIMIT = 4;\n\tpublic static var made = [for (i in 0...3) i * LIMIT];\n"
			+ "\tpublic static var twice = (x:Int) -> x * made.length;\n\tpublic var next = (x:Int) -> twice(x) + LIMIT;\n"
			+ "\tpublic var seen:Array<T> = [];\n\tpublic function new() {}\n}";
		var mainSource =
			"class Main { static function main():Int return Moved.above(1) + Moved.below(3) + Moved.traced(2) + User.use(4); }";
		function calls(result:CompileResult, caller:String, callee:String):Bool {
			for (fn in result.ir.functions)
				if (fn.name == caller && IrRows.calls(fn, callee))
					return true;
			return false;
		}
		var edits = [
			{
				label: "lines inserted above a function",
				path: "Moved.hx",
				text: movedSource.replace("\tpublic static function below",
					"\t// a comment\n\n\tpublic static function below"),
				kept: ["Moved.below", "User.use", "Callee.new"],
				changed: ["Moved.traced"]
			},
			{
				label: "lines inserted above an inlined callee",
				path: "Callee.hx",
				text: "// a comment\n\n" + calleeSource,
				kept: ["Callee.new", "User.use", "Moved.below"],
				changed: []
			},
			{
				label: "lines inserted above initializers",
				path: "Held.hx",
				text: "// a comment\n\n" + heldSource,
				kept: ["Callee.new", "Moved.below"],
				changed: []
			}
		];
		for (edit in edits)
			for (live in [false, true])
				try {
					var files = [
						"Moved.hx" => movedSource,
						"Callee.hx" => calleeSource,
						"User.hx" => userSource,
						"Held.hx" => heldSource,
						"Main.hx" => mainSource
					];
					var compiler = newCompiler(files);
					compiler.livePatching = live;
					var first = compiler.compile("Main");
					if (!live && calls(first, "User.use", "Callee.new"))
						throw "the fixture's constructor is not inlined into its caller";
					var warm = rebuild(compiler, files, files -> files.set(edit.path, edit.text));
					for (name in warm.regenerated)
						for (kept in edit.kept)
							if (name == kept || (name.find(kept + ":") != null))
								throw 'lines inserted above generated $name again: ${warm.regenerated}';
					for (name in edit.changed)
						if (warm.regenerated.indexOf(name) < 0)
							throw '$name holds its line as a value but was not generated again: ${warm.regenerated}';
					if (live) {
						for (name in warm.changedFunctions)
							for (kept in edit.kept)
								if (name == kept || (name.find(kept + ":") != null))
									throw 'the patch carries $name';
						for (name in edit.changed)
							if (warm.changedFunctions.indexOf(name) < 0)
								throw 'the patch does not carry $name, whose line changed';
					}
					if (!live) {
						var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
							freshBytes =
								newCompiler(files).withClassIdsOf(compiler).compile("Main").artifact.hashLink()
								.hashLinkBytes()
								.toBytes();
						if (warmBytes.compare(freshBytes) != 0)
							throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
					}
				} catch (error:Dynamic) {
					failures.push('${edit.label}${live ? ", live" : ""}: ${ValueText.of(error)}');
				}
	}

	/**
	 * A generic class specialized for a structure is another specialization once the structure's fields change. The old one's
	 * lambdas (`ObjectMap.keyValueIterator`'s) name it, but they belong to its methods and do not keep it: the warm build has
	 * only what a fresh one has.
	 */
	static function specializationOfAnEditedStructure(failures:Array<String>):Void {
		for (check in [false, true])
			try {
				// Each run starts from the sources before the edit, which `rebuild` writes into `files`.
				var files = [
					"Key.hx" => "typedef Key = { final name:String; final a:Int; }",
					"Info.hx" => "class Info { public final n:Int; public function new(n:Int) this.n = n; }",
					"Table.hx"
						=> "class Table { public final types = new runtime.ObjectMap<Key, Info>(); public function new() {} }",
					"Main.hx"
						=> "class Main { static function main():Int { var table = new Table(), key:Key = {name: \"x\", a: 1}; "
						+ "table.types.set(key, new Info(41)); var total = 0; for (k => v in table.types) total += k.a + v.n; "
						+ "trace([for (k in table.types.keys()) k.name]); return total; } }"
				];
				var compiler = newCompiler(files);
				compiler.options = new CompileOptions({checkReuse: check});
				compiler.compile("Main");
				var warm = rebuild(compiler, files, files -> {
					files.set("Key.hx", "typedef Key = { final name:String; final a:Int; final b:Int; }");
					files.set("Main.hx", (files.get("Main.hx") ?? "").replace("a: 1}", "a: 1, b: 0}"));
				}),
					freshCompiler = newCompiler(files).withClassIdsOf(compiler),
					fresh = freshCompiler.compile("Main");
				var warmClasses = specializedClasses(compiler), freshClasses = specializedClasses(freshCompiler);
				if (warmClasses != freshClasses)
					throw 'the warm typed program has other specializations than a fresh one\nwarm:  $warmClasses\nfresh: $freshClasses';
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('after an edit of a structure a generic class is specialized for${check ? ", checked" : ""}: '
					+ ValueText.of(error));
			}
	}

	/**
	 * A key path literal is one helper with its accessors, however many units use the path. An edit that types one of them again
	 * (the root's constructor, a function that uses the path) leaves the others unchanged, a static initializer of another module
	 * among them: the warm build keeps the helpers for them, as a fresh one has them.
	 */
	static function keyPathHelpersOfAnEditedUnit(failures:Array<String>):Void {
		var edits = [
			{label: "the root's constructor", path: "Values.hx", from: "gap = 1.0", to: "gap = 1.5"},
			{label: "a function that uses the path", path: "First.hx", from: "2.0", to: "2.0 + 0.0"}
		];
		for (check in [false, true])
			for (edit in edits)
				try {
					var files = [
						"Values.hx" => "struct Values { public var gap:Float; public function new() gap = 1.0; }",
						"Rules.hx"
							=> "class Rules { public static final gap:WritableKeyPath<Values, Float> = \\Values.gap; }",
						"First.hx"
							=> "class First { public static function set(v:Values):Void { var path:WritableKeyPath<Values, Float> = \\Values.gap; path.set(v, 2.0); } }",
						"Main.hx"
							=> "class Main { static function main():Int { var v = new Values(); First.set(v); Rules.gap.set(v, Rules.gap.get(v) + 40.0); return v.gap == 42.0 ? 42 : 1; } }"
					];
					var compiler = newCompiler(files);
					compiler.options = new CompileOptions({checkReuse: check});
					compiler.compile("Main");
					var warm = rebuild(compiler, files,
						files -> files.set(edit.path,
						(files.get(edit.path) ?? "").replace(edit.from, edit.to))),
						fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
					var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
						freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
					if (warmBytes.compare(freshBytes) != 0)
						throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				} catch (error:Dynamic) {
					failures.push('after an edit of ${edit.label} with a key path${check ? ", checked" : ""}: ${ValueText.of(error)}');
				}
	}

	/**
	 * An enum value converted to an interface is wrapped in the adapter class of the enum and the interface, whichever code
	 * converts it: editing one converting function so it converts no more must leave the adapter to the others.
	 */
	static function enumInterfaceAdaptersOfAnEditedUnit(failures:Array<String>):Void {
		var edits = [
			{label: "the first converting function", path: "First.hx"},
			{label: "the second converting function", path: "Second.hx"}
		];
		for (check in [false, true])
			for (edit in edits)
				try {
					var files = [
						"Named.hx" => "interface Named { function label():String; }",
						"Shade.hx"
							=> "enum Shade implements Named { Red; Green; public function label():String return this == Red ? \"r\" : \"g\"; }",
						"First.hx"
							=> "class First { public static function label(s:Shade):String { var n:Named = s; return n.label(); } }",
						"Second.hx"
							=> "class Second { public static function label(s:Shade):String { var n:Named = s; return n.label(); } }",
						"Main.hx"
							=> "class Main { static function main():Int return First.label(Red) + Second.label(Green) == \"rg\" ? 42 : 1; }"
					];
					var compiler = newCompiler(files);
					compiler.options = new CompileOptions({checkReuse: check});
					compiler.compile("Main");
					var warm = rebuild(compiler, files,
						files -> files.set(edit.path,
						(files.get(edit.path) ?? "").replace("{ var n:Named = s; return n.label(); }",
						"return s == Red ? \"r\" : \"g\";"))),
						fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
					var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
						freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
					if (warmBytes.compare(freshBytes) != 0)
						throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				} catch (error:Dynamic) {
					failures.push('after an edit of ${edit.label} with an enum interface adapter${check ? ", checked" : ""}: ${ValueText.of(error)}');
				}
	}

	/**
	 * A generated helper is typed from a declaration its requester need not name: `Type.enumEq` on a `Tree` compares its `Leaf`
	 * payload with `Leaf`'s helper, and `==` on a `Box` compares its `Value` field with `Value`'s. Editing the inner declaration
	 * leaves the requester's module alone, yet a fresh build types both helpers from the edited declaration, so the warm one must.
	 */
	static function helpersOfAnEditedDeclaration(failures:Array<String>):Void {
		var cases = [
			{
				label: "Type.enumEq after an enum its argument's payload names gains a constructor",
				files: [
					"Leaf.hx" => "enum Leaf { X; Y; }",
					"Tree.hx" => "enum Tree { P(leaf:Leaf); Q; }",
					"Same.hx"
						=> "class Same { public static function trees(x:Tree, y:Tree):Bool return runtime.EnumOf.enumEq(x, y); }",
					"Main.hx" => "class Main { static function main():Int return Same.trees(P(X), P(Y)) ? 1 : 42; }"
				],
				edit: [
					"Leaf.hx" => "enum Leaf { X; Y; Z(i:Int); }",
					"Main.hx"
						=> "class Main { static function main():Int return Same.trees(P(Z(1)), P(Z(2))) ? 1 : 42; }"
				]
			},
			{
				label: "== on an enum after an enum its payload names gains a constructor",
				files: [
					"Leaf.hx" => "enum Leaf implements Equatable { X; Y; }",
					"Tree.hx" => "enum Tree implements Equatable { P(leaf:Leaf); Q; }",
					"Same.hx" => "class Same { public static function trees(x:Tree, y:Tree):Bool return x == y; }",
					"Main.hx" => "class Main { static function main():Int return Same.trees(P(X), P(Y)) ? 1 : 42; }"
				],
				edit: [
					"Leaf.hx" => "enum Leaf implements Equatable { X; Y; Z(i:Int); }",
					"Main.hx"
						=> "class Main { static function main():Int return Same.trees(P(Z(1)), P(Z(2))) ? 1 : 42; }"
				]
			},
			{
				label: "a hash of an enum after an enum its payload names gains a constructor",
				files: [
					"Leaf.hx" => "enum Leaf implements Hashable { X; Y; }",
					"Tree.hx" => "enum Tree implements Hashable { P(leaf:Leaf); Q; }",
					"Same.hx"
						=> "class Same { public static function hash(x:Tree):Int return std.Hashing.hash(x); }",
					"Main.hx"
						=> "class Main { static function main():Int return Same.hash(P(X)) != Same.hash(P(Y)) ? 42 : 1; }"
				],
				edit: [
					"Leaf.hx" => "enum Leaf implements Hashable { X; Y; Z(i:Int); }",
					"Main.hx"
						=> "class Main { static function main():Int return Same.hash(P(Z(1))) != Same.hash(P(Z(2))) ? 42 : 1; }"
				]
			},
			{
				label: "== on a struct after an enum its field names gains a constructor",
				files: [
					"Value.hx" => "enum Value implements Equatable { Empty; Item(n:Int); }",
					"Box.hx"
						=> "struct Box implements Equatable { public final value:Value; public function new(value:Value) this.value = value; }",
					"Same.hx" => "class Same { public static function boxes(x:Box, y:Box):Bool return x == y; }",
					"Main.hx"
						=> "class Main { static function main():Int return Same.boxes(new Box(Item(1)), new Box(Item(2))) ? 1 : 42; }"
				],
				edit: [
					"Value.hx" => "enum Value implements Equatable { Empty; Item(n:Int); Pair(a:Int, b:Int); }",
					"Main.hx"
						=> "class Main { static function main():Int return Same.boxes(new Box(Pair(1, 1)), new Box(Pair(1, 2))) ? 1 : 42; }"
				]
			},
			// The walks and steps read a signature as a key of its own: an edit of a signature alone must reach them.
			{
				label: "an enum kept inline after a method's signature gains it",
				files: [
					"Small.hx" => "enum Small { A; B(i:Int); }",
					"Holder.hx"
						=> "class Holder { public function new() {} public function take(i:Int):Int return i; }",
					"Main.hx"
						=> "class Main { static function main():Int { var s = Small.B(2); var n = switch s { case B(i): i; case A: 0; }; return new Holder().take(n); } }"
				],
				edit: [
					"Holder.hx"
						=> "class Holder { public function new() {} public function take(i:Int, ?s:Small):Int return i; }"
				]
			},
			{
				label: "a closed tag after the argument a function passes it to becomes dynamic",
				files: [
					"Tag.hx" => "enum Tag { Red; Green; }",
					"Sink.hx" => "class Sink { public static function keep(x:Tag):Int return x == Tag.Red ? 1 : 2; }",
					"Main.hx" => "class Main { static function main():Int return Sink.keep(Tag.Green) + 40; }"
				],
				edit: [
					"Sink.hx"
						=> "class Sink { public static function keep(x:Dynamic):Int return x == Tag.Red ? 1 : 2; }"
				]
			},
			{
				label: "a nullable scalar candidate after its argument becomes nullable",
				files: [
					"Count.hx"
						=> "class Count { @:noInline public static function plus(x:Int):Int return x + 1; }",
					"Main.hx" => "class Main { static function main():Int return Count.plus(41); }"
				],
				edit: [
					"Count.hx"
						=> "class Count { @:noInline public static function plus(x:Null<Int>):Int return x == null ? 0 : x + 1; }"
				]
			}
		];
		for (scenario in cases)
			for (check in [false, true])
				try {
					var files = [for (path => text in scenario.files) path => text], compiler = newCompiler(files);
					compiler.options = new CompileOptions({checkReuse: check});
					compiler.compile("Main");
					var warm = rebuild(compiler, files,
						files -> for (path => text in scenario.edit) files.set(path, text)),
						fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
					var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
						freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
					if (warmBytes.compare(freshBytes) != 0)
						throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				} catch (error:Dynamic) {
					failures.push('${scenario.label}${check ? ", checked" : ""}: ${ValueText.of(error)}');
				}
	}

	/**
	 * A `@:generic` class's own body is typed with its parameters erased, and a call of one of its methods there asks for no
	 * specialization at `Dynamic`, which nothing in the IR names: a rebuild with nothing changed, which keeps that body, has the
	 * program a fresh build has, and reuses the module.
	 */
	static function genericClassCallingItsOwnMethods(failures:Array<String>):Void {
		var files = [
			"Tally.hx"
				=> "@:generic class Tally<T> { public function new() {} public function count(n:Int):Int return step(n); function step(n:Int):Int return n + 1; }",
			"Main.hx" => "class Main { static function main():Int return new Tally<String>().count(41); }"
		];
		for (check in [false, true])
			try {
				var compiler = newCompiler(files);
				compiler.options = new CompileOptions({checkReuse: check});
				compiler.compile("Main");
				var reuse = rebuild(compiler, files, files -> {}).metrics.reuse,
					wanted = check ? "ir" : "ir+module";
				if (reuse != wanted)
					throw 'expected reuse "$wanted" but the build reported "$reuse"';
			} catch (error:Dynamic) {
				failures.push('a rebuild without an edit of a @:generic class that calls its own methods${check ? ", checked" : ""}: '
					+ ValueText.of(error));
			}
	}

	/**
	 * A generic enum's value put in `Dynamic` asks for the enum's creator, which makes the enum's specialization at `Dynamic` and is
	 * named after it. Nothing else names that specialization: a warm build that keeps the creator, after an edit of another module,
	 * must keep the specialization with it, as a fresh build makes both.
	 */
	static function creatorOfAGenericEnum(failures:Array<String>):Void {
		for (check in [false, true])
			try {
				var files = [
					"Opt.hx" => "enum Opt<T> { Some(value:T); Empty; }",
					"Hold.hx" => "import Opt; class Hold { public static function boxed():Dynamic return Some(1); }",
					"Other.hx" => "class Other { public static function n():Int return 40; }",
					"Main.hx"
						=> "class Main { static function main():Int return Hold.boxed() != null ? Other.n() + 2 : 1; }"
				];
				var compiler = newCompiler(files);
				compiler.options = new CompileOptions({checkReuse: check});
				compiler.compile("Main");
				var warm = rebuild(compiler, files,
					files -> files.set("Other.hx", "class Other { public static function n():Int return 39 + 1; }")),
					fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('after an edit of a module beside a generic enum boxed to Dynamic${check ? ", checked" : ""}: '
					+ ValueText.of(error));
			}
	}

	/**
	 * A function made generic is typed per call, as specializations named after their type arguments, and no longer as a function of
	 * its own name: the warm build must drop the function the last build typed under that name, as a fresh build never makes it.
	 */
	static function functionMadeGeneric(failures:Array<String>):Void {
		for (check in [false, true])
			try {
				var files = [
					"Fill.hx" => "class Fill { public static function listed(x:Int):Array<Int> return [x, x]; }",
					"Main.hx" => "class Main { static function main():Int return Fill.listed(21).length * 21; }"
				];
				var compiler = newCompiler(files);
				compiler.options = new CompileOptions({checkReuse: check});
				compiler.compile("Main");
				var warm = rebuild(compiler, files, files -> {
					files.set("Fill.hx",
						"class Fill { public static function listed<T>(x:T):Array<T> return [x, x]; }");
					files.set("Main.hx",
						(files.get("Main.hx") ?? "").replace("Fill.listed(21)", "Fill.listed(\"a\")"));
				}),
					fresh = newCompiler(files).withClassIdsOf(compiler).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('after a function is made generic${check ? ", checked" : ""}: ' + ValueText.of(error));
			}
	}

	/**
	 * A library static's initializer was the last to reach a library function, which the edit also changes, as std.io.Stdio's and
	 * Sys's eager streams were made lazy: the walk of a build whose edit can drop a reach must reach what a fresh build's does, not
	 * the changed bodies the last build kept, so the warm build drops the function and the class only it constructs, with its
	 * dispatch entries and the specializations its methods ask for, as a fresh build never types them.
	 */
	static function staticInitializerDropped(failures:Array<String>):Void {
		// The class the initializer constructs is in the edited module, so the edit changes its bodies too.
		var standard =
			" class Standard implements Source { public function new() {} public function read():Int return check([41]); "
			+ "static function check<T>(values:Array<T>):T return values[0]; }",
			eager =
				"class Streams { static final input:Source = make(); static function make():Source return new Standard(); "
				+ "public static function count():Int return 1; }" + standard,
			lazy =
				"class Streams { static var input:Null<Source>; static function make():Source { var made = new Standard(); "
				+ "return made; } public static function count():Int return 1; }" + standard;
		function compilerOf(streams:String):Compiler {
			var compiler = newCompiler([
				"Main.hx"
					=> "class Main { static function main():Int { var source:Source = new Other(); return source.read() + Streams.count(); } }"
			]);
			compiler.update("Source.hx", "interface Source { function read():Int; }", null, null, true);
			compiler.update("Other.hx",
				"class Other implements Source { public function new() {} public function read():Int return 40; }",
				null, null, true);
			compiler.update("Streams.hx", streams, null, null, true);
			return compiler;
		}
		for (check in [false, true])
			try {
				var compiler = compilerOf(eager);
				compiler.options = new CompileOptions({checkReuse: check});
				compiler.compile("Main");
				compiler.update("Streams.hx", lazy, null, null, true);
				compiler.addSourceRoot("stdlib");
				var warm = compiler.compile("Main"),
					fresh = compilerOf(lazy).withClassIdsOf(compiler).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
			} catch (error:Dynamic) {
				failures.push('after a library static initializer that was the last to reach a changed library function is removed${check ? ", checked" : ""}: '
					+ ValueText.of(error));
			}
	}

	/** The specialized classes of the last typed program and the types the generic owners are named for, sorted. */
	static function specializedClasses(compiler:Compiler):String {
		var program = compiler.lastTypedProgram;
		if (program == null)
			throw "no typed program";
		var names = [for (entry in program.classes) if (entry.specializationOrigin != null) entry.name],
			aliases = [for (key in program.genericOwnerAliases.keys()) key];
		std.Comparison.sort(names);
		std.Comparison.sort(aliases);
		return names.concat(aliases).join("\n");
	}

	/** The names of the anonymous types of the last typed program, sorted: a warm program lists what a fresh one does. */
	/**
	 * The structures of the program the last build lowered, by name: the typed program lists only those the build's typing met,
	 * and the build adds those of the units it kept (`FrontendCompilation.publishKeptStructures`).
	 */
	static function anonymousTypes(compiler:Compiler):String {
		var snapshot = compiler.sessionScope.pipelineSnapshot;
		if (snapshot == null)
			throw "no lowered program";
		var names = [
			for (object in snapshot.ir.objects)
				if (object.name.startsWith("$anon:")) object.name
		];
		std.Comparison.sort(names);
		return names.join("\n");
	}

	static function memoryByKindAndScratchRelease(failures:Array<String>):Void {
		try {
			var files = initialSources();
			var instance = newCompiler(files);
			instance.compile("Main");
			instance.sessionScope.stageMemos.pack();
			instance.sessionScope.stageMemos.releaseScratch();
			instance.state.queries.releaseScratch();
			var cold = SessionMemoryReport.snapshotCompiler(instance);
			if (cold.kinds.length == 0)
				throw "expected registered query kinds";
			if (cold.undeclaredKinds.length > 0)
				throw 'undeclared query memory classes: ${cold.undeclaredKinds.join(", ")}';
			if (cold.scratchBytes != 0)
				throw 'expected 0 scratch bytes after releaseScratch, got ${cold.scratchBytes}';
			if (cold.functions <= 0 || cold.totalBytes <= 0 || cold.bytesPerFunction <= 0)
				throw 'unexpected memory totals: functions=${cold.functions} total=${cold.totalBytes}';
			if (cold.byClass.length != QueryMemoryClass.COUNT)
				throw 'expected ${QueryMemoryClass.COUNT} memory classes, got ${cold.byClass.length}';
			var byName = new Map<String, QueryMemoryClass>();
			for (k in cold.kinds)
				byName.set(k.name, k.memoryClass);
			if (byName.get("fact") != QueryMemoryClass.Decides)
				throw "expected fact query kind to have Decides memory class";
			if (byName.get("ir-generation") != QueryMemoryClass.Recomputable)
				throw "expected ir-generation query kind to have Recomputable memory class";
			if (byName.get("hl-lowered") != QueryMemoryClass.Output)
				throw "expected hl-lowered query kind to have Output memory class";
			if (byName.get("hl-sections") != QueryMemoryClass.Output)
				throw "expected hl-sections query kind to have Output memory class";
			for (moved in [
				"ir-warm dispatch-walk",
				"ir-warm class-ids",
				"ir-warm value-declarations",
				"hl-warm shared-calls",
				"hl-warm non-null-fields"
			])
				if (byName.get(moved) != QueryMemoryClass.Recomputable)
					throw 'expected $moved to be registered with Recomputable memory class';
			var storeNames = [for (s in cold.stores) s.name => true];
			for (expectedStore in ["state.editorModels", "state.irAuxiliaryTables", "state.backend.hashLink"])
				if (!storeNames.exists(expectedStore))
					throw 'expected $expectedStore in SessionMemoryReport stores';

			// After a warm body edit, releasing scratch again must leave 0 scratch bytes and 0 undeclared kinds.
			rebuild(instance, files,
				f -> f.set("Lib.hx", libSource.replace("return a + b;", "return a + b + 0;")));
			instance.sessionScope.stageMemos.pack();
			instance.sessionScope.stageMemos.releaseScratch();
			instance.state.queries.releaseScratch();
			var warm = SessionMemoryReport.snapshotCompiler(instance);
			if (warm.undeclaredKinds.length > 0)
				throw 'undeclared query memory classes after warm edit: ${warm.undeclaredKinds.join(", ")}';
			if (warm.scratchBytes != 0)
				throw 'expected 0 scratch bytes after warm edit releaseScratch, got ${warm.scratchBytes}';
		} catch (error:Dynamic) {
			failures.push("memory by kind and scratch release: " + ValueText.of(error));
		}
	}

	static function packedIrPositionsAndDebugAssignments(failures:Array<String>):Void {
		try {
			var anchor = compiler.core.SourceAnchor.file("PackedPosTest.hx");
			var cases:Array<{
				located:Bool,
				start:Int,
				end:Int,
				line:Int,
				col:Int,
				endLine:Int,
				endCol:Int,
				genText:Bool,
				reason:Null<String>
			}> = [
				{
					located: true,
					start: 12,
					end: 25,
					line: 3,
					col: 4,
					endLine: 3,
					endCol: 17,
					genText: false,
					reason: null
				},
				{
					located: true,
					start: 65535,
					end: 65535 + 65535,
					line: 1023,
					col: 255,
					endLine: 1023 + 63,
					endCol: 255,
					genText: true,
					reason: "debug location"
				},
				{
					located: true,
					start: 120000,
					end: 250000,
					line: 2500,
					col: 400,
					endLine: 2650,
					endCol: 512,
					genText: false,
					reason: "wide-test"
				},
				{
					located: true,
					start: -1,
					end: -1,
					line: 42,
					col: 0,
					endLine: 42,
					endCol: 1,
					genText: true,
					reason: null
				},
				{
					located: true,
					start: 100,
					end: 90,
					line: 10,
					col: 5,
					endLine: 9,
					endCol: 2,
					genText: false,
					reason: null
				},
				{
					located: false,
					start: 0,
					end: 0,
					line: 0,
					col: 0,
					endLine: 0,
					endCol: 0,
					genText: false,
					reason: "unlocated"
				}
			];
			for (c in cases) {
				var p = compiler.ir.IrPosition.make(c.located, anchor, c.start, c.end, c.line, c.col, c.endLine,
					c.endCol, c.genText, c.reason);
				var expectedAnchor = c.located ? anchor : 0;
				if (p.located() != c.located || p.anchor() != expectedAnchor || p.start() != c.start
					|| p.end() != c.end || p.line() != c.line || p.column() != c.col || p.endLine() != c.endLine
					|| p.endColumn() != c.endCol || p.generatedText() != c.genText
					|| p.generatedReason() != c.reason)
					throw 'IrPosition roundtrip mismatch for start=${c.start} line=${c.line}';
			}
			var unpacked:std.collections.ReadonlyArray<compiler.backend.hl.HlFunction.HlDebugAssignment> = [
				{name: 7, position: -1, scopeEnd: -1},
				{name: 11, position: 4, scopeEnd: 19}
			];
			var packed:std.collections.ReadonlyArray<Int> = [7, -1, -1, 11, 4, 19];
			var fnFromStructs = compiler.backend.hl.HlFunction.ofBody(0, 0, [], compiler.backend.hl.HlBody.EMPTY,
				null, unpacked);
			var fnFromPacked = compiler.backend.hl.HlFunction.ofBody(0, 0, [], compiler.backend.hl.HlBody.EMPTY, null,
				null, packed);
			if (compiler.backend.hl.HlFunctionEquality.difference(fnFromStructs, fnFromPacked) != null)
				throw "packed and struct HlDebugAssignment functions differ";
			var roundtrip = fnFromPacked.debugAssignments;
			if (roundtrip.length != 2 || roundtrip[0].name != 7 || roundtrip[0].position != -1
				|| roundtrip[1].name != 11 || roundtrip[1].position != 4 || roundtrip[1].scopeEnd != 19)
				throw "HlFunction.debugAssignments getter roundtrip mismatch";
		} catch (error:Dynamic) {
			failures.push("packed IrPosition and HlDebugAssignment: " + ValueText.of(error));
		}
	}

	/**
	 * Removing a function without adding a new one must still sweep its retired slot from `irGeneration`, per-function stage
	 * memos, and `IrInlineQueries` (`forms`, `callees`, `cleaned`), and acknowledging live publications must discard
	 * superseded committed undo values on warm caches while keeping retraction working.
	 */
	static function retiredFunctionMemoEviction(failures:Array<String>):Void {
		try {
			var withHelper =
				"class Main {\n\tstatic function gone(x:Int):Int return x * 3 + 1;\n\tstatic function main():Int return gone(5);\n}";
			var withoutHelper = "class Main {\n\tstatic function main():Int return 16;\n}";
			var compiler = newCompiler(["Main.hx" => withHelper]);
			compiler.livePatching = true;
			compiler.enablePublicationTracking();
			var first = compiler.compile("Main");
			compiler.acknowledgePublication(first.revision);
			var goneSymbol = IrSymbol.of("Main.gone"),
				goneKey = goneSymbol.functionKey(),
				memos = compiler.sessionScope.stageMemos,
				inliner = memos.inliner();
			if (compiler.state.irGeneration.kept(goneSymbol.id) == null)
				throw "initial build did not record Main.gone in irGeneration";
			var formSlotBefore = inliner.forms.slotOf(goneKey);
			if (formSlotBefore < 0 || inliner.cleanedOf(formSlotBefore) == null)
				throw "initial build did not record Main.gone in inliner";

			// Remove Main.gone without adding any new function.
			compiler.update("Main.hx", withoutHelper);
			var second = compiler.compile("Main");
			compiler.acknowledgePublication(second.revision);
			memos.pack();
			if (compiler.state.irGeneration.kept(goneSymbol.id) != null)
				throw "retired Main.gone remained in irGeneration after removal";
			if (inliner.forms.kept(goneKey) != null)
				throw "retired Main.gone remained in IrInlineQueries.forms after removal";
			if (inliner.cleanedOf(formSlotBefore) != null)
				throw "retired Main.gone remained in IrInlineQueries.cleaned after pack";
			if (inliner.callees.kept(goneKey) != null)
				throw "retired Main.gone remained in IrInlineQueries.callees after removal";

			// Retraction to revision 1 still works after discarding superseded committed undo values on warm caches.
			if (!compiler.retractPublication(first.revision))
				throw "retractPublication to revision 1 failed";
			var third = compiler.compile("Main");
			compiler.acknowledgePublication(third.revision);
			if (third.revision <= second.revision)
				throw "post-retraction revision did not advance";
		} catch (error:Dynamic) {
			failures.push("retired function memo eviction: " + ValueText.of(error));
		}
	}

	/**
	 * Release warm edits with `IrIntFieldRanges` (`post-inline-int-ranges`): verifies byte-identical output vs fresh builds
	 * across (1) unrelated body edits hitting the O(dirty) fast path with zero `ProgramChange` losses, (2) editing a tracked
	 * `I32` field writer from non-negative to negative and back (reverting/restoring `UnsignedMod`), (3) adding/removing a
	 * dynamic `Reflect.setField` write, and (4) removing and re-adding the sole `Mod` function (`modCount` 1 -> 0 -> 1).
	 */
	static function intFieldRangesWarmEdits(failures:Array<String>):Void {
		try {
			var rngSource = "class Rng {\n"
				+ "\tpublic var rnd:Int;\n"
				+ "\tpublic function new() { rnd = 42; }\n"
				+ "\tpublic function gen():Int {\n"
				+ "\t\trnd = (rnd * 3877 + 29573) % 139968;\n"
				+ "\t\treturn rnd;\n"
				+ "\t}\n"
				+ "}\n";
			var auxSource = "class Aux {\n"
				+ "\tpublic static function bump(x:Int):Int return x + 1;\n"
				+ "}\n";
			var entrySource = "class Main {\n"
				+ "\tstatic function main():Int {\n"
				+ "\t\tvar r = new Rng();\n"
				+ "\t\treturn Aux.bump(r.gen());\n"
				+ "\t}\n"
				+ "}\n";
			var files:Map<String, String> = [
				"Rng.hx" => rngSource,
				"Aux.hx" => auxSource,
				"Main.hx" => entrySource
			];
			var compiler = newCompiler(files);
			compiler.developmentMetadata = false;
			compiler.compile("Main");

			function checkMatchesFresh(label:String, warm:CompileResult, checkLosses:Bool = true):Void {
				if (checkLosses) {
					var visits = warm.metrics.stageVisits;
					if (visits == null)
						throw '$label: missing stageVisits';
					if (visits.losses.length > 0)
						throw '$label: lost changes after ${visits.losses.join(", ")}';
				}
				var fresh = newCompiler(files).withClassIdsOf(compiler);
				fresh.developmentMetadata = false;
				var expected = fresh.compile("Main");
				if (warm.artifact.hashLink().hashLinkBytes().toBytes()
					.compare(expected.artifact.hashLink().hashLinkBytes().toBytes()) != 0)
					throw '$label: warm module bytes differ from fresh build';
			}

			// 1. Unrelated body edit (hits O(dirty) fast path, keeps UnsignedMod).
			var bodyEdit = rebuild(compiler, files,
				f -> f.set("Aux.hx", auxSource.replace("x + 1", "x + 2")));
			checkMatchesFresh("unrelated body edit", bodyEdit);

			// 2. Edit field writer to negative initializer (must re-solve and revert UnsignedMod -> Mod).
			var negEdit = rebuild(compiler, files,
				f -> f.set("Rng.hx", rngSource.replace("rnd = 42;", "rnd = -10;")));
			checkMatchesFresh("negative field write edit", negEdit);

			// 3. Restore non-negative initializer (must re-solve and re-enable UnsignedMod).
			var posEdit = rebuild(compiler, files, f -> f.set("Rng.hx", rngSource));
			checkMatchesFresh("restored positive field write edit", posEdit);

			// 4. Add dynamic reflective write (must invalidate all instance fields and revert UnsignedMod -> Mod).
			var reflEdit = rebuild(compiler, files,
				f -> f.set("Aux.hx",
				"class Aux {\n"
				+ "\tpublic static function bump(x:Int):Int {\n"
				+ "\t\tvar o:Dynamic = {};\n"
				+ "\t\tvar k = x > 0 ? \"rnd\" : \"other\";\n"
				+ "\t\truntime.DynamicAccess.setField(o, k, -5);\n"
				+ "\t\treturn x + 2;\n"
				+ "\t}\n"
				+ "}\n"));
			checkMatchesFresh("dynamic Reflect.setField edit", reflEdit, false);

			// 5. Remove dynamic reflective write (must re-solve with object schema and re-enable UnsignedMod).
			var unreflEdit = rebuild(compiler, files,
				f -> f.set("Aux.hx", auxSource.replace("x + 1", "x + 3")));
			checkMatchesFresh("removed Reflect.setField edit", unreflEdit, false);

			// 6. Remove Mod completely (modCount -> 0), then unrelated edit, then restore Mod (modCount 0 -> 1).
			var noModEdit = rebuild(compiler, files,
				f -> f.set("Rng.hx", rngSource.replace("(rnd * 3877 + 29573) % 139968", "rnd + 1")));
			checkMatchesFresh("removed Mod edit", noModEdit);
			var noModBodyEdit = rebuild(compiler, files,
				f -> f.set("Aux.hx", auxSource.replace("x + 1", "x + 4")));
			checkMatchesFresh("body edit with zero Mods", noModBodyEdit);
			var restoreModEdit = rebuild(compiler, files, f -> f.set("Rng.hx", rngSource));
			checkMatchesFresh("restored Mod edit", restoreModEdit);
		} catch (error:Dynamic) {
			failures.push("int field ranges warm edits: " + ValueText.of(error));
		}
	}

	static function newCompiler(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
