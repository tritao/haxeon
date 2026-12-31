using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.query.NarrowColumn;

/**
 * One warm edit after another in a session gives the bytes of a fresh build of the same sources. A body edit keeps what the
 * session knows of the functions it does not change (the on-demand assembly's functions, the values of the whole-program steps);
 * the edits after it change which functions are reached, a signature, what a closure and a generic call make, the names
 * modules see, fail to compile, and go back. Under `--check-reuse` each kept answer is also compared with one made anew.
 */
class ServerBodyEditWarmMain {
	static final MAIN =
		"class Main { static function main():Int { var total = 0; for (i in 0...3) total += Work.run(i) + Other.run(i); return total; } }";

	static final OTHER =
		"class Other { public static function run(seed:Int):Int { var box = new Box<String>('s' + seed); var f = (x:Int) -> x + seed; return f(box.get().byteLength()); } }";

	static final BOX =
		"class Box<T> { final value:T; public function new(value:T) this.value = value; public function get():T return value; }";

	static final SPARE = "class Spare { public static function twice(x:Int):Int return x * 2; }";

	static function work(body:String):String
		return "class Work { public static function run(seed:Int):Int {\n" + body + "\n} }";

	static final PLAIN = work("var k = 15;\nreturn seed + k;");

	static final EDITS:Array<{name:String, file:String, text:String}> = [
		{name: "a constant", file: "Work.hx", text: work("var k = 16;\nreturn seed + k;")},
		{name: "the constant again", file: "Work.hx", text: work("var k = 17;\nreturn seed + k;")},
		{name: "a line more", file: "Work.hx", text: work("var k = 17;\n\nreturn seed + k;")},
		{
			name: "a closure",
			file: "Work.hx",
			text: work("var k = 17;\nvar add = (x:Int) -> x + k + seed;\nreturn add(seed);")
		},
		{name: "a generic call", file: "Work.hx", text: work("return new Box<Int>(seed).get() + 1;")},
		{name: "a function reached anew", file: "Work.hx", text: work("return Spare.twice(seed);")},
		{name: "it is no longer reached", file: "Work.hx", text: work("var k = 3;\nreturn seed + k;")},
		{name: "the program as it was", file: "Work.hx", text: PLAIN},
		{
			name: "a body of another module",
			file: "Other.hx",
			text: OTHER.replace("f(box.get().byteLength())", "f(box.get().byteLength()) + 1")
		},
		{name: "a body of the first again", file: "Work.hx", text: work("var k = 18;\nreturn seed + k;")},
		{name: "a parameter more", file: "Work.hx", text: PLAIN.replace("seed:Int", "seed:Int, step:Int = 2")},
		{
			name: "and its body",
			file: "Work.hx",
			text: work("return seed + step;").replace("seed:Int", "seed:Int, step:Int = 4")
		},
		{name: "the signature taken back", file: "Work.hx", text: PLAIN},
		{
			name: "a generic body",
			file: "Box.hx",
			text: BOX.replace("return value;", "{ var held = value;\n\nreturn held; }")
		},
		// The names every module sees change, then are kept again by the body edit after it.
		{
			name: "a type more",
			file: "Spare.hx",
			text: SPARE + "\nclass Extra { public static function one():Int return 1; }"
		},
		{name: "it is used", file: "Work.hx", text: work("return seed + Spare.twice(1);")},
		{name: "a body under the new names", file: "Work.hx", text: work("return seed + Spare.twice(2);")},
		// A build that fails leaves what the session kept of the last one as it was.
		{name: BROKEN, file: "Work.hx", text: work("return seed + missing;")},
		{name: "a body after the failure", file: "Work.hx", text: work("\n\nreturn seed + Spare.twice(3);")},
		{name: "a file whose code is all gone", file: "Work.hx", text: work("return seed;")},
		{name: "everything as at the start", file: "Work.hx", text: PLAIN}
	];

	static inline final BROKEN = "an edit that does not compile";

	static function main():Void {
		columns();
		var failures:Array<String> = [];
		for (check in [false, true]) {
			var files = [
				"Main.hx" => MAIN,
				"Work.hx" => PLAIN,
				"Other.hx" => OTHER,
				"Box.hx" => BOX,
				"Spare.hx" => SPARE
			],
				session = compilerOf(files, check);
			session.compile("Main");
			for (edit in EDITS) {
				var label = edit.name + (check ? ", checked" : "");
				if (edit.name == BROKEN) {
					session.update(edit.file, edit.text);
					var failed = false;
					try
						session.compile("Main")
					catch (error:Dynamic)
						failed = true;
					if (!failed)
						failures.push('$label: compiled');
					continue;
				}
				try {
					files.set(edit.file, edit.text);
					session.update(edit.file, edit.text);
					var expected = compilerOf(files,
						false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
						warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
					if (warm.compare(expected) != 0)
						failures.push('$label: the warm module differs from a fresh one');
				} catch (error:Dynamic)
					failures.push('$label: $error');
			}
		}
		if (failures.length > 0)
			throw failures.join("\n");
		println("OK");
	}

	/** The scans by entry (`NarrowColumn.nextUsedBelow`, `nextUsedSet`) of columns held wide, narrow and in runs. */
	static function columns():Void {
		for (count in [3, 100, 5000])
			for (narrow in [false, true]) {
				var used = new NarrowColumn(), values = new NarrowColumn();
				for (index in 0...count) {
					used.push(index % 3 == 0 ? 0 : 7);
					values.push(index % 5 == 0 ? 0 : 1000 + (index >> 6));
				}
				if (narrow) {
					used.narrow();
					values.narrow();
				}
				for (limit in [0, 1, 1001, 100000]) {
					var below = values.nextUsedBelow(used, limit, 0), set = values.nextUsedSet(used, 0);
					for (index in 0...count) {
						if (used[index] != 0 && values[index] < limit) {
							if (below != index)
								throw 'nextUsedBelow($limit) of $count gives $below for $index';
							below = values.nextUsedBelow(used, limit, index + 1);
						}
						if (used[index] != 0 && values[index] != 0) {
							if (set != index)
								throw 'nextUsedSet of $count gives $set for $index';
							set = values.nextUsedSet(used, index + 1);
						}
					}
					if (below != -1 || set != -1)
						throw 'a scan of $count entries goes past them';
				}
			}
	}

	static function compilerOf(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({
			checkReuse: check,
			nullSafety: [new NullSafetyRule("", Off)]
		});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
