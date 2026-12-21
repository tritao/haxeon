using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;

/**
 * What lowering reads of a class, in a warm session: code that names a class's fields reads those fields and the class's shape
 * (`HlLoweringView.field`, `HlLoweringView.shape`), not the class whole. A class that gains a field keeps the lowered code of the
 * unchanged functions that read its other fields; one whose fields move to other slots, to another class or to another type, or
 * whose base changes, builds the bytes of a fresh build. The verifier reads a class the same way (`IrVerifyObjects`), and checks
 * none of those functions again, and the inliner, none of whose class descriptions say the field (`IrInliner.describe`), goes on from
 * its last run.
 */
class LoweringFieldFactsMain {
	static inline final READERS = 24;

	static final baseSource = "class Base { public var y:Int = 1; public function new() {} }";

	static final spotSource =
		"class Spot extends Base { public var x:Int; public function new(x:Int) { super(); this.x = x; } }";

	static final pairSource =
		"struct Pair { public var a:Int; public var b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } public function first():Int return a; }";

	static final tinySource = "class Tiny { public static function one():Int return 1; }";

	static final mainSource =
		"class Main { static function main():Int { var s = new Spot(3); return Readers.all(s, 1) + Readers.inherited(s, 1) + Readers.pair(new Pair(1, 2), 1) + s.y; } }";

	/** Functions that read `Spot.x`, one that reads `Base.y` and one that reads `Pair.a`, each calling itself so that none is inlined. */
	static function readersSource():String {
		var text = "class Readers {\n\tpublic static function all(s:Spot, n:Int):Int return 0";
		for (index in 0...READERS)
			text += ' + r$index(s, n)';
		text += ";\n";
		for (index in 0...READERS)
			text +=
				'\tstatic function r$index(s:Spot, n:Int):Int return n > 0 ? r$index(s, n - 1) : s.x + Tiny.one() + $index;\n';
		text += "\tpublic static function inherited(s:Spot, n:Int):Int return n > 0 ? inherited(s, n - 1) : s.y;\n";
		text += "\tpublic static function pair(p:Pair, n:Int):Int return n > 0 ? pair(p, n - 1) : p.a + p.first();\n";
		return text + "}";
	}

	static function main():Void {
		for (check in [false, true]) {
			edit("Spot.hx", spotSource, "public var x:Int; ", "public var x:Int; public var w:Float = 1.5; ", check,
				true,
				"a class gains a field after the one read");
			edit("Spot.hx", spotSource, "public var x:Int; ", "public var w:Float = 1.5; public var x:Int; ", check,
				false,
				"a class gains a field before the one read");
			edit("Base.hx", baseSource, "public var y:Int = 1; ", "public var y:Int = 1; public var z:Int = 2; ", check,
				false, "a base gains a field");
			var unread = StringTools.replace(spotSource, "public var x:Int; ",
				"public var x:Int; public var u:Int = 4; ");
			edit("Spot.hx", unread, "public var u:Int = 4; ", "", check, false, "a class loses a field nothing reads");
			edit("Spot.hx", unread, "u:Int = 4", "u:Float = 4.5", check, false, "a field nothing reads changes type");
			edit("Pair.hx", pairSource, "public var a:Int; ", "public var z:Float = 0.5; public var a:Int; ", check,
				false, "a struct gains a field before the one read");
			edits([
				"Base.hx" => "class Base { public function new() {} }",
				"Spot.hx" => StringTools.replace(spotSource, "public var x:Int; ",
					"public var x:Int; public var y:Int = 1; ")
			], [], check, false, "a field moves to the derived class");
			edits([
				"Base.hx" => StringTools.replace(baseSource, "y:Int = 1; ", "y:Int = 1; public var x:Int = 0; "),
				"Spot.hx" => StringTools.replace(spotSource, "public var x:Int; ", "")
			], [], check, false, "a field moves to the base");
			edits([
				"Mid.hx" => "class Mid extends Base { public var m:Int = 9; public function new() { super(); } }",
				"Spot.hx" => StringTools.replace(spotSource, "extends Base", "extends Mid")
			], [], check, false, "a class comes between a class and its base");
			// Inlined into every reader: more than the inliner goes on from its last run for.
			edit("Tiny.hx", tinySource, "return 1;", "return 2;", check, false,
				"a function every reader inlines changes");
		}
		Sys.println("PASS: lowering reads the fields it names, and a class that gains one keeps its unchanged readers");
	}

	/** `edits` of one file: in `source`, which `path` holds first, `from` becomes `to`. */
	static function edit(path:String, source:String, from:String, to:String, check:Bool, keeps:Bool, what:String):Void {
		edits([path => StringTools.replace(source, from, to)], [path => source], check, keeps, what);
	}

	/**
	 * Builds the program, with the files of `first` in place of its own, gives it the files of `changed`, and compares the warm
	 * build with a fresh one; with `keeps`, the warm build lowers none of the readers again.
	 */
	static function edits(changed:Map<String, String>, first:Map<String, String>, check:Bool, keeps:Bool,
			what:String):Void {
		var files = [
			"Base.hx" => baseSource,
			"Spot.hx" => spotSource,
			"Pair.hx" => pairSource,
			"Readers.hx" => readersSource(),
			"Tiny.hx" => tinySource,
			"Main.hx" => mainSource
		];
		for (path => text in first)
			files.set(path, text);
		var compiler = newCompiler(files, check);
		compiler.compile("Main");
		var layout = inlinerLayout(compiler);
		for (path => text in changed) {
			if (files.get(path) == text)
				throw 'the edit changes nothing: $what';
			files.set(path, text);
			compiler.update(path, text);
		}
		compiler.addSourceRoot("stdlib");
		var warm = compiler.compile("Main"),
			fresh = newCompiler(files, false).compile("Main"),
			label = ' ($what${check ? ", checked" : ""})',
			warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
			freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
		if (warmBytes.compare(freshBytes) != 0)
			throw 'the warm module differs from a fresh one$label (${warmBytes.length} and ${freshBytes.length} bytes)';
		var lowered = warm.metrics.moduleFunctions - warm.metrics.linkedFunctions;
		if (keeps && lowered >= READERS)
			throw 'the warm build lowered $lowered functions again$label, with $READERS readers the edit leaves alone';
		var verified = -1;
		for (pass in warm.metrics.irPassCosts)
			if (pass.name == "verifier")
				verified = pass.read;
		// Checking reuse, every function is verified again.
		if (keeps && !check && (verified < 0 || verified >= READERS))
			throw 'the warm build verified $verified functions again$label, with $READERS readers the edit leaves alone';
		// A run that goes on from the last one shares its layout.
		if (keeps && !check && (layout == null || inlinerLayout(compiler) != layout))
			throw 'the warm build ran the inliner over every function$label';
	}

	static function inlinerLayout(session:Compiler):Null<compiler.ir.passes.IrInliner.IrInlineLayout>
		return session.sessionScope.stageMemos.inliner().lastRun()?.layout;

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.meterPasses = true;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
