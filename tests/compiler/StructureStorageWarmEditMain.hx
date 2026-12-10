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
		for (check in [false, true]) {
			var files = ["Inner.hx" => innerClass, "Main.hx" => mainSource], compiler = newCompiler(files, check);
			compiler.compile("Main");
			for (inner in [innerStruct, innerClass]) {
				files.set("Inner.hx", inner);
				compiler.update("Inner.hx", inner);
				var warm = compiler.compile("Main"), fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one after Inner became ${inner == innerStruct ? "a value type" : "a class"} '
						+ '(${warmBytes.length} and ${freshBytes.length} bytes, check: $check)';
			}
		}
		// ADR 0040: flipping a structure between closed and open in another module must relower unchanged readers whose bodies were released.
		var readerSource = "typedef Pair = {x:Int, y:Int};\nfunction sum(p:Pair):Int return p.x + p.y;\n";
		var closedMain = "import Reader.Pair;\nfunction main():Int return Reader.sum({x: 20, y: 22});\n";
		var openMain =
			"import Reader.Pair;\nfunction main():Int { var d:Dynamic = {x: 20, y: 22}; var p:Pair = d; return Reader.sum(p); }\n";
		for (check in [false, true]) {
			var files = ["Reader.hx" => readerSource, "Main.hx" => closedMain], compiler = newCompiler(files, check);
			compiler.compile("Main");
			for (mainSrc in [openMain, closedMain]) {
				files.set("Main.hx", mainSrc);
				compiler.update("Main.hx", mainSrc);
				var warm = compiler.compile("Main"), fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'the warm module differs from a fresh one after Pair became ${mainSrc == openMain ? "open" : "closed"} '
						+ '(${warmBytes.length} and ${freshBytes.length} bytes, check: $check)';
			}
		}
		Sys.println("PASS: a warm build reads a structure field again when an edit changes how its record stores it");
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
