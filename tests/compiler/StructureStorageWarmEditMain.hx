using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A structure field's access is read or written in place only when the shape's record stores the field as one slot of the
 * access's type (`IrStructureAccess`): a record stores a value object inline. An edit that makes the field's class a value type
 * changes that while the function accessing it is the same, so its rewrite is made again: the warm module is the fresh one's,
 * in a build as it is and in one checking its reuse.
 */
class StructureStorageWarmEditMain {
	static final innerClass = "class Inner { public var v:Int; public function new(v:Int) this.v = v; }";
	static final innerStruct = "struct Inner { public final v:Int; public function new(v:Int) this.v = v; }";
	static final mainSource = "typedef Holder = {p:Inner};\n"
		+ "function read(holder:Holder):Int return holder.p.v;\n"
		+ "function main():Int return read({p: new Inner(42)});\n";

	static function main():Void {
		edits("Inner", ["Inner.hx" => innerClass, "Main.hx" => mainSource], "Inner.hx", [innerStruct, innerClass]);
		// ADR 0040: flipping a structure between closed and open in another module must relower its unchanged readers, and only
		// them: each shape's openness is a fact of its own, which `other` (another shape) and `plain` (none) never read.
		var readerSource = "typedef Pair = {x:Int, y:Int};\ntypedef Other = {a:Int};\n"
			+ "function sum(p:Pair):Int return p.x + p.y;\n"
			+ "function other(o:Other):Int return o.a;\n"
			+ "function plain(v:Int):Int return v + 1;\n";
		var closedMain = "import Reader.Pair;\n"
			+ "function main():Int return Reader.sum({x: 20, y: 22}) + Reader.other({a: 1}) + Reader.plain(1);\n";
		var openMain = "import Reader.Pair;\n"
			+ "function main():Int { var d:Dynamic = {x: 20, y: 22}; var p:Pair = d; "
			+ "return Reader.sum(p) + Reader.other({a: 1}) + Reader.plain(1); }\n";
		edits("Pair", ["Reader.hx" => readerSource, "Main.hx" => closedMain], "Main.hx", [openMain, closedMain],
			(warm, index, check) -> {
				var state = index == 0 ? "open" : "closed";
				if (warm.regenerated.indexOf("Reader.sum") < 0)
					throw 'Reader.sum reads Pair\'s openness but was not lowered again after Pair became $state: ${warm.regenerated}';
				for (name in ["Reader.other", "Reader.plain"])
					if (warm.retyped.indexOf(name) >= 0 || warm.regenerated.indexOf(name) >= 0)
						throw '$name never reads Pair\'s openness but was made again after Pair became $state '
							+ '(retyped ${warm.retyped}, regenerated ${warm.regenerated}, check: $check)';
			});
		// A helper taking a structure, inlined where a literal is passed, reads and writes the literal's record in place after
		// inlining (`IrPostInlineCleanup`) only for a field the record stores as one slot: an edit making the held class a value
		// type, or the literal one the helper does not see exactly, changes which accesses fold.
		var counterSource = "typedef Counter = {count:Int, item:Inner};\n"
			+ "function bump(c:Counter, by:Int):Int { c.count = c.count + by; return c.count + c.item.v; }\n";
		var literalMain = "function main():Int return Bump.bump({count: 1, item: new Inner(2)}, 39);\n";
		var dynamicMain =
			"function main():Int { var d:Dynamic = {count: 1, item: new Inner(2)}; var c:Bump.Counter = d; return Bump.bump(c, 39); }\n";
		var files = ["Inner.hx" => innerClass, "Bump.hx" => counterSource, "Main.hx" => literalMain];
		edits("Inner of an inlined helper's literal", files, "Inner.hx", [innerStruct, innerClass]);
		edits("the literal of an inlined helper", files, "Main.hx", [dynamicMain, literalMain]);
		Sys.println("PASS: a warm build reads a structure field again when an edit changes how its record stores it");
	}

	/**
	 * Builds `files`, then sets `path` to each of `texts` in turn: each warm build is a fresh one's bytes, in a build as it is and
	 * in one checking its reuse.
	 */
	static function edits(what:String, files:Map<String, String>, path:String, texts:Array<String>,
			?after:(warm:compiler.Compiler.CompileResult, index:Int, check:Bool) -> Void):Void {
		var initial = files.get(path);
		for (check in [false, true]) {
			files.set(path, initial);
			var compiler = newCompiler(files, check);
			compiler.compile("Main");
			for (index in 0...texts.length) {
				files.set(path, texts[index]);
				compiler.update(path, texts[index]);
				var warm = compiler.compile("Main"), fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one after edit $index of $what '
						+ '(${warmBytes.length} and ${freshBytes.length} bytes, check: $check)';
				if (after != null)
					after(warm, index, check);
			}
		}
		files.set(path, initial);
	}

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
