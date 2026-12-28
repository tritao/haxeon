using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.query.QueryStore.StoredQueries;

/**
 * An edit of a function changes what calls of it may do (`IrFunctionEffects`), and with it the loops of functions that are not
 * edited, however many calls away: `Cell.loop` reads a field that leaves the loop only while `Near.mix`, which calls `Far.step`, writes
 * nothing. Each edit gives the bytes of a fresh build: one after another in a session, and as the first build after a restart from
 * the query store.
 */
class CalleeEffectsWarmEditMain {
	static inline final IDENTITY = "callee effects";

	static final MAIN = "class Main { static function main():Int return new Cell().loop(5); }";
	static final CELL =
		"class Cell { public static var seen:Null<Cell>; public var v:Int = 3; public function new() seen = this; "
		+ "public function loop(n:Int):Int { var sum = 0; for (i in 0...n) sum += Near.mix(i, n) + v; return sum; } }";
	static final NEAR = "class Near { public static function mix(a:Int, b:Int):Int return Far.step(a ^ b) + 1; }";
	static final PURE = "return a * 3;";

	/** Bodies of `Far.step` or `Near.mix`, whether the loop's field read leaves the loop with each, and the edit's name. */
	static final EDITS:Array<{
		name:String,
		file:String,
		text:String,
		hoists:Bool
	}> = [
		{
			name: "the callee's callee writes the field",
			file: "Far.hx",
			text: far("var c = Cell.seen; if (c != null) c.v = a; return a;"),
			hoists: false
		},
		{
			name: "it writes another way",
			file: "Far.hx",
			text: far("var c = Cell.seen; if (c != null) c.v += a; return a;"),
			hoists: false
		},
		{name: "it writes no more", file: "Far.hx", text: far(PURE), hoists: true},
		{name: "it calls itself", file: "Far.hx", text: far("return a <= 0 ? 1 : step(a - 1);"), hoists: true},
		{
			name: "it calls back, and writes",
			file: "Far.hx",
			text: far("Cell.seen = null; return a <= 0 ? 1 : Near.mix(a - 1, 0);"),
			hoists: false
		},
		{name: "it calls back", file: "Far.hx", text: far("return a <= 0 ? 1 : Near.mix(a - 1, 0);"), hoists: true},
		{
			name: "it runs what it is not known to",
			file: "Far.hx",
			text: far("return hook(a); public static dynamic function hook(a:Int):Int return a;"),
			hoists: false
		},
		{
			name: "it writes on its way to a throw alone",
			file: "Far.hx",
			text: far("if (a > 99) { Cell.seen = null; throw \"far\"; } return a;"),
			hoists: true
		},
		{
			name: "the callee no longer calls it",
			file: "Near.hx",
			text: "class Near { public static function mix(a:Int, b:Int):Int { Cell.seen = null; return a; } }",
			hoists: false
		}
	];

	static function far(body:String):String {
		var end = body.indexOf("; public");
		return "class Far { public static function step(a:Int):Int { "
			+ (end < 0 ? body + " } }" : body.substr(0, end) + "; } " + body.substr(end + 2) + " }");
	}

	static function main():Void {
		var failures:Array<String> = [];
		for (check in [false, true]) {
			var files = ["Main.hx" => MAIN, "Cell.hx" => CELL, "Near.hx" => NEAR, "Far.hx" => far(PURE)],
				session = compilerOf(files, check);
			var first = session.compile("Main");
			if (!hoists(first.ir.functions))
				failures.push("the loop keeps the field read though nothing it calls writes");
			for (edit in EDITS) {
				var label = edit.name + (check ? ", checked" : "");
				try {
					var stored = session.state.queries.save(IDENTITY, true).bytes();
					files.set(edit.file, edit.text);
					session.update(edit.file, edit.text);
					var fresh = compilerOf(files, false).compile("Main"),
						expected = fresh.artifact.hashLink().hashLinkBytes().flatten();
					if (hoists(fresh.ir.functions) != edit.hoists)
						failures.push('$label: the field read ${edit.hoists ? "stays in" : "leaves"} the loop');
					var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().flatten();
					if (warm.compare(expected) != 0)
						failures.push('$label: the warm module differs from a fresh one');
					var restarted = compilerOf(files, check,
						stored).compile("Main").artifact.hashLink().hashLinkBytes().flatten();
					if (restarted.compare(expected) != 0)
						failures.push('$label: the module after a restart differs from a fresh one');
				} catch (error:Dynamic)
					failures.push('$label: $error');
			}
		}
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("OK");
	}

	/** Whether `Cell.loop` reads the field in another block than the one that makes the loop's call. */
	static function hoists(functions:Array<IrFunction>):Bool {
		for (fn in functions) {
			if (!StringTools.endsWith(fn.name, "Cell.loop"))
				continue;
			var body = fn.encodedBody(), call = -1, read = -1;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Call && StringTools.endsWith(body.symbol(row).name, "Near.mix"))
						call = block;
					else if (body.opcode(row) == IrOpcode.FieldGet)
						read = block;
					row = body.nextRow(row);
				}
			}
			if (call < 0 || read < 0)
				throw "Cell.loop calls Near.mix and reads the field";
			return call != read;
		}
		throw "the program has Cell.loop";
	}

	/** Without inlining, so that what `Cell.loop` knows of its callee is its effects alone. */
	static function compilerOf(files:Map<String, String>, check:Bool, ?stored:haxe.io.Bytes):Compiler {
		var compiler = stored == null ? new Compiler("stdlib")
			: new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, [stored]));
		if (stored != null && !compiler.storeLoaded)
			throw "the store does not load";
		compiler.livePatching = false;
		compiler.developmentMetadata = false;
		compiler.options = new CompileOptions({
			inlining: false,
			checkReuse: check,
			nullSafety: [new NullSafetyRule("", Off)],
			compatHaxe: true
		});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
