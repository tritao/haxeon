import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import runtime.NumberText;
import std.bytes.SegmentedBytes;
import std.memory.Collector;
import std.process.Environment;

/** Repeatedly add and remove the last root of two specializations in one plain compiler session. */
class GenericChurnMain {
	static function session(check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		// Keep the definitions observable so the count checks are independent of inlining.
		compiler.options = new CompileOptions({inlining: false, checkReuse: check, verifyIr: check});
		compiler.update("Lib.hx", "class Lib { public static function pick<T>(a:T,b:T):T return a; }");
		return compiler;
	}

	static function build(compiler:Compiler, source:String, expected:Int, edit:Int):SegmentedBytes {
		compiler.update("Main.hx", source);
		var result = compiler.compile("Main", null, false);
		var count = 0;
		for (fn in result.ir.functions)
			if (fn.name.startsWith("$generic:Lib.pick["))
				count++;
		if (count != expected)
			throw 'edit $edit expected $expected specializations and found $count';
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(result.artifact));
	}

	static function main():Void {
		var args = Environment.arguments();
		var cycles = args.length == 0 ? 500 : NumberText.parseIntPrefix(args[0]) ?? 0;
		if (cycles < 1 || args.length > 2 || (args.length == 2 && args[1] != "--check-reuse"))
			throw "usage: GenericChurnMain [CYCLES [--check-reuse]]";
		var expressions = [
			"42",
			"Lib.pick(42,1)",
			'Lib.pick(40,1) + Lib.pick("aa","b").byteLength()',
			'Lib.pick("aa","b").byteLength() + 40'
		];
		var sources = [for (expr in expressions) 'function main():Int return $expr;'];
		var counts = [0, 1, 2, 1];
		var fresh = [for (i in 0...sources.length) build(session(false), sources[i], counts[i], i)];
		var warm = session(args.length == 2);
		var edits = cycles * sources.length;
		for (edit in 0...edits + 1) {
			var state = edit % sources.length;
			var bytes = build(warm, sources[state], counts[state], edit);
			if (!fresh[state].equals(bytes))
				throw 'edit $edit differs from a fresh build of state $state';
			// Compare the same program, after both roots have disappeared.
			if (edit % 100 == 0 || edit == edits)
				Collector.printLiveCensus('churn-$edit');
		}
		println('PASS: $edits edits in $cycles cycles matched fresh output and specialization counts');
	}
}
