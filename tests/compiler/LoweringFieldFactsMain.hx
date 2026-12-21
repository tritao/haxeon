using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;

/**
 * What lowering reads of a class, in a warm session: code that names a class's fields reads those fields and the class's shape
 * (`HlLoweringView.field`, `HlLoweringView.shape`), not the class whole. A class that gains a field keeps the lowered code of the
 * unchanged functions that read its other fields; one whose fields move to other slots, or whose base gains a field, builds the
 * bytes of a fresh build. The verifier reads a class the same way (`IrVerifyObjects`), and checks none of those functions again.
 */
class LoweringFieldFactsMain {
	static inline final READERS = 24;

	static final baseSource = "class Base { public var y:Int = 1; public function new() {} }";

	static final spotSource =
		"class Spot extends Base { public var x:Int; public function new(x:Int) { super(); this.x = x; } }";

	static final mainSource =
		"class Main { static function main():Int { var s = new Spot(3); return Readers.all(s, 1) + s.y; } }";

	/** Functions that read `Spot.x`, each calling itself so that none is inlined. */
	static function readersSource():String {
		var text = "class Readers {\n\tpublic static function all(s:Spot, n:Int):Int return 0";
		for (index in 0...READERS)
			text += ' + r$index(s, n)';
		text += ";\n";
		for (index in 0...READERS)
			text += '\tstatic function r$index(s:Spot, n:Int):Int return n > 0 ? r$index(s, n - 1) : s.x + $index;\n';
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
		}
		Sys.println("PASS: lowering reads the fields it names, and a class that gains one keeps its unchanged readers");
	}

	/**
	 * Builds the program, replaces `from` by `to` in `path`, and compares the warm build with a fresh one; with `keeps`, the warm
	 * build lowers none of the readers again.
	 */
	static function edit(path:String, source:String, from:String, to:String, check:Bool, keeps:Bool, what:String):Void {
		var files = [
			"Base.hx" => baseSource,
			"Spot.hx" => spotSource,
			"Readers.hx" => readersSource(),
			"Main.hx" => mainSource
		];
		var compiler = newCompiler(files, check);
		compiler.compile("Main");
		var edited = StringTools.replace(source, from, to);
		if (edited == source)
			throw 'the edit changes nothing: $what';
		files.set(path, edited);
		compiler.update(path, edited);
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
	}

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
