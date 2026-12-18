using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass.IrFactSource;
import compiler.ir.reuse.IrStageFacts;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * A warm build after an edit that changes only a fact an IR stage reads about another function or declaration, and not the
 * function that reads it, gives the bytes of a fresh build. A per-function stage's memo (`IrStageQueries`) keeps the reader's
 * rewrite while the facts it read are unchanged (`IrStageFacts`), so each edit here leaves `Main`'s source as it is and changes one fact:
 * whether a callee is a nullable scalar candidate (`IrNullableScalarFlow`, the first and the last callee a reader asks about), the
 * form a value constructor expands to (`IrValueConstructors`), and whether an enum can be stored as its tag (`IrEnumTagLowering`).
 * Three edits change what such a fact describes along with the reader's IR or its lowering: a callee's arity (a call fills a new
 * optional argument), an enum tag that escapes to Dynamic (a release build then gives the enum a boxed descriptor, so the type
 * the lowering of its readers shares with Int parts from it), and a field's never-null status (which lowering reads).
 *
 * An edit of a class whose objects an unchanged reader makes (a field more, on the class or its base, a class that becomes a
 * value, a method more) gives the bytes of a fresh build too (`objectEdit`): a field's slot follows the fields of its bases.
 */
class WarmStageFactsMain {
	static final calcSource =
		"class Calc { public static function first(x:Null<Int>):Int return x == null ? 0 : x * 2; public static function last(x:Null<Int>):Int return x == null ? 1 : x + 1; }";

	/** The boxed copy makes the argument escape, so the callee is no longer a candidate. */
	static final escaping = "{ var boxed:Dynamic = x; return boxed == null ? 0 : 2; }";

	static final pairSource =
		"struct Pair { public var a:Int; public var b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } }";

	static final colorSource = "enum Color { Red; Green; Blue; }";
	static final leakSource =
		"class Leak { public static function hold():Int return 0; static function keep(value:Dynamic):Int return value == null ? 1 : 0; }";
	static final cellSource = "class Cell { public var item:String; public function new() item = \"cell\"; }";
	static final clearSource = "class Clear { public static function run(cell:Cell):Int return 0; }";

	static final mainSource =
		"class Main { static function main():Int return calls(3) + made(4) + pick(Red) + (same(Green) == Green ? 1 : 0) + Leak.hold() + size(new Cell()) + Clear.run(new Cell()); "
		+ "static function calls(v:Int):Int return Calc.first(v) + Calc.first(null) + Calc.last(v) + Calc.last(null); "
		+ "static function made(x:Int):Int { var p = new Pair(x, 2); return p.a + p.b; } "
		+ "static function pick(c:Color):Int return switch c { case Red: 1; case Green: 2; case Blue: 3; case _: 0; } "
		+ "static function same(c:Color):Color return c; "
		+ "static function size(cell:Cell):Int return cell.item.length; }";

	static final baseSource = "class Base { public var tag:Int = 7; public function new() {} }";
	static final boxSource =
		"class Box extends Base { public var v:Int; public function new(v:Int) { super(); this.v = v; } public function get():Int return v; }";
	static final partSource = "class Part { public var n:Int; public function new(n:Int) this.n = n; }";
	static final holderSource =
		"class Holder { public var part:Part; public function new(part:Part) this.part = part; }";
	static final objectMainSource = "class Main { static function main():Int return boxed(3) + held(4); "
		+ "static function boxed(x:Int):Int { var box = new Box(x); return box.get() + box.tag; } "
		+ "static function held(x:Int):Int { var holder = new Holder(new Part(x)); return holder.part.n; } }";

	/** A program whose `Main` makes objects the cleanup after inlining takes apart, so it reads their classes. */
	static function objectSources():Map<String, String>
		return [
			"Base.hx" => baseSource,
			"Box.hx" => boxSource,
			"Part.hx" => partSource,
			"Holder.hx" => holderSource,
			"Main.hx" => objectMainSource
		];

	static function initialSources():Map<String, String>
		return [
			"Calc.hx" => calcSource,
			"Pair.hx" => pairSource,
			"Color.hx" => colorSource,
			"Leak.hx" => leakSource,
			"Cell.hx" => cellSource,
			"Clear.hx" => clearSource,
			"Main.hx" => mainSource
		];

	static function indexedFunction(name:String, value:Int):IrFunction {
		var builder = new IrBuilder();
		builder.returnValue(builder.constInt(value));
		return builder.finish(name, I32, Ordinary);
	}

	static function stablePositions():Void {
		var first = indexedFunction("indexed", 1),
			last = indexedFunction("indexed", 2),
			helper = indexedFunction("extra", 3),
			positions:Array<Int> = [];
		var before = new IrFunctionIndex("before", [first, last], null, positions);
		before.materialize();
		if (!before.holds(last) || before.holds(first))
			throw "The last function of a name must win";
		before.add(helper);
		if (!before.holds(helper))
			throw "An added function must be visible to its pass";
		var replacement = indexedFunction("indexed", 4);
		var after = new IrFunctionIndex("after", [first, replacement], null, positions);
		if (after.find("indexed") != replacement || after.findSymbol(helper.symbol) != null
			|| after.at(-1) != null || !before.holds(last))
			throw "Reusing positions must read current functions and keep additions local";
	}

	/**
	 * A memo of a stage two builds did not use outlives a fact it read: the fact's id then names one of a later stage. Checked before
	 * that stage runs, the memo does not hold, and nothing asks the stage.
	 */
	static function droppedFact():Void {
		var database = new QueryDatabase(),
			facts = database.register(new IrStageFacts()),
			memos = database.register(new ComputedQueryKind<Int>("memo", (left, right) -> left == right)),
			source = new CountedFacts();
		function build(stage:String, keys:Array<String>):Int {
			database.newRevision(false);
			var space = facts.run(database, stage, source);
			for (key in keys)
				facts.read(database, facts.id(space, 0, key));
			return space;
		}
		// More facts than a build leaves unread without dropping them.
		var many = [for (index in 0...3000) "fact " + index];
		var first = build("first", many), slot = memos.slotFor(1);
		memos.begin(database, slot);
		facts.read(database, facts.id(first, 0, "fact 0"));
		memos.end(database, slot, 1);
		database.sweep();
		build("later", ["another"]);
		if (database.sweep() != 0)
			throw "A build that does not run a stage must keep its facts";
		build("first", ["another"]);
		if (database.sweep() < many.length)
			throw "The facts no build read must be dropped";
		build("later", [for (key in many) "later " + key]);
		database.sweep();
		build("first", ["another"]);
		if (memos.current(database, slot))
			throw "A memo that read a dropped fact must not hold";
	}

	static function main():Void {
		stablePositions();
		droppedFact();
		var failures:Array<String> = [];
		edit(failures, "after the first callee a reader asks about stops being a nullable scalar candidate",
			files -> files.set("Calc.hx",
			StringTools.replace(calcSource, "return x == null ? 0 : x * 2;", escaping)));
		edit(failures, "after the last callee a reader asks about stops being a nullable scalar candidate",
			files -> files.set("Calc.hx",
			StringTools.replace(calcSource, "return x == null ? 1 : x + 1;", escaping)));
		edit(failures, "after a callee gains an optional nullable argument",
			files -> files.set("Calc.hx",
			StringTools.replace(calcSource, "first(x:Null<Int>)", "first(x:Null<Int>, ?y:Null<Int>)")));
		edit(failures, "after an edit of a value constructor a reader expands",
			files -> files.set("Pair.hx", StringTools.replace(pairSource, "this.b = b;", "this.b = b + 1;")));
		edit(failures, "after an enum a reader passes on gains a constructor with a payload",
			files -> files.set("Color.hx", StringTools.replace(colorSource, "Blue; }", "Blue; Mixed(level:Int); }")));
		edit(failures, "after an enum's tag escapes to a Dynamic argument in another module",
			files -> files.set("Leak.hx",
			StringTools.replace(leakSource, "hold():Int return 0;", "hold():Int return keep(Color.Green);")));
		edit(failures, "after another module stores null into a field a reader reads",
			files -> files.set("Clear.hx",
			StringTools.replace(clearSource, "return 0;", "{ cell.item = null; return 0; }")));
		objectEdit(failures, "after a class a reader makes gains a field",
			files -> files.set("Box.hx",
			StringTools.replace(boxSource, "public var v:Int;", "public var v:Int; public var w:Int = 1;")));
		objectEdit(failures, "after the base of a class a reader makes gains a field",
			files -> files.set("Base.hx", StringTools.replace(baseSource, "public var tag:Int = 7;",
			"public var tag:Int = 7; public var more:Int = 2;")));
		objectEdit(failures, "after the class of a field a reader reads becomes a value",
			files -> files.set("Part.hx", StringTools.replace(partSource, "class Part", "struct Part")));
		objectEdit(failures, "after a class a reader calls gains a method",
			files -> files.set("Box.hx", StringTools.replace(boxSource, "public function get():Int return v;",
			"public function get():Int return v; public function twice():Int return v * 2;")));
		for (release in [false, true])
			try {
				toggleTypeTest(release);
			} catch (error:Dynamic) {
				failures.push("toggling a type test, release=" + release + ": " + Std.string(error));
			}
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: a warm build after an edit of a fact a stage reads equals a fresh one");
	}

	/** An empty summary must drop the previous type-test helper request. Restoring the test must request it again. */
	static function toggleTypeTest(release:Bool):Void {
		// Keep other requests on both sides of the edited function. A later edit must replay
		// the retained requests in order, including ones restored by the previous edit.
		function probe(body:String):String
			return "class Probe { public static function first(x:Dynamic):Int return Std.isOfType(x, Left) ? 1 : 0;"
				+ " public static function run(x:Dynamic):Int return " + body + ";"
				+ " public static function last(x:Dynamic):Int return Std.isOfType(x, Right) ? 1 : 0; }";
		var test = probe("Std.isOfType(x, Cell) ? 1 : 0");
		var files = [
			"Cell.hx" => cellSource,
			"Left.hx" => "class Left { public function new() {} }",
			"Right.hx" => "class Right { public function new() {} }",
			"Probe.hx" => test,
			"Main.hx" => "class Main { static function main():Int return Probe.first(new Left())"
				+ " + Probe.run(new Cell()) + Probe.last(new Right()); }"
		];
		var compiler = newCompiler(files, release, false);
		compiler.compile("Main");
		for (source in [probe("0"), test, probe("Std.isOfType(x, Cell) ? 2 : 0")]) {
			files.set("Probe.hx", source);
			compiler.update("Probe.hx", source);
			compiler.addSourceRoot("stdlib");
			var warm = compiler.compile("Main"), fresh = newCompiler(files, release, true).compile("Main");
			if (warm.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw 'warm and fresh modules differ for $source';
		}
	}

	static function edit(failures:Array<String>, label:String, change:Map<String, String>->Void):Void
		editOf(failures, label, initialSources, false, change);

	/** An edit of a class, with inlining on: the stages after it then read the classes of the objects `Main` makes. */
	static function objectEdit(failures:Array<String>, label:String, change:Map<String, String>->Void):Void
		editOf(failures, label, objectSources, true, change);

	/**
	 * An edit of `sources` that leaves `Main` as it is, built warm in development and in release mode (which alone closes enum
	 * tags), each as it is and checking its reuse, against a fresh build.
	 */
	static function editOf(failures:Array<String>, label:String, sources:() -> Map<String, String>, inlining:Bool,
			change:Map<String, String>->Void):Void {
		for (release in [false, true])
			for (check in [false, true])
				try {
					var files = sources(),
						reader = files.get("Main.hx"),
						compiler = newCompiler(files, release, check, inlining);
					compiler.compile("Main");
					change(files);
					if (files.get("Main.hx") != reader)
						throw "the edit changes the reader";
					for (path => text in files)
						compiler.update(path, text);
					compiler.addSourceRoot("stdlib");
					var warm = compiler.compile("Main"),
						fresh = newCompiler(files, release, false, inlining).compile("Main");
					if (StringTools.startsWith(warm.metrics.reuse, "ir"))
						throw 'the build reused "${warm.metrics.reuse}" after an edit';
					var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
						freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
					if (warmBytes.compare(freshBytes) != 0)
						throw 'the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
				} catch (error:Dynamic) {
					failures.push(label + (release ? ", release" : "") + (check ? ", checked" : "") + ": "
						+ Std.string(error));
				}
	}

	/**
	 * With inlining off no callee's body is copied into `Main`: what `Main` reads of its callees goes through the stages' facts.
	 */
	static function newCompiler(files:Map<String, String>, release:Bool, check:Bool, inlining = false):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.developmentMetadata = !release;
		compiler.options = new CompileOptions({
			inlining: inlining,
			checkReuse: check,
			nullSafety: [new NullSafetyRule("", Off)]
		});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}

/** Facts that all have the same value. */
private class CountedFacts extends IrFactSource {
	public function new() {}

	override public function fact(kind:Int, key:String):Int
		return 1;
}
