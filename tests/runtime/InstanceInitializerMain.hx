using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;

class InstanceInitializerMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			"class Box { public var value:Int = 40; } function main():Int { return new Box().value; }");
		var first = compiler.compile("Main");
		if (!first.artifact.hashLink().functionIndices.exists("Box.new"))
			throw "Implicit constructor was not generated for an instance initializer";
		var main = compiler.modules.get("Main");
		if (main == null)
			throw "Main is not in the compilation";
		main.irFunctions.remove("Box.new");
		compiler.update("Main.hx",
			"class Box { public var value:Int = 40; } function main():Int { var box = new Box(); return box.value; }");
		var recovered = compiler.compile("Main");
		if (!recovered.regenerated.contains("Box.new"))
			throw "Missing implicit constructor body was not rebuilt";
		compiler.update("Main.hx",
			"class Box { public var value:Int; } function main():Int { return new Box().value; }");
		var changed = compiler.compile("Main");
		if (changed.artifact.hashLink().functionIndices.exists("Box.new"))
			throw "Removed instance initializer left a stale implicit constructor";
		compiler.update("Main.hx",
			"class Box { public var value:Int = 41; } function main():Int { return new Box().value; }");
		var added = compiler.compile("Main");
		if (!added.artifact.hashLink().functionIndices.exists("Box.new"))
			throw "Added instance initializer did not restore the implicit constructor";
		Sys.println("PASS: instance initializer constructor invalidation");
	}
}
