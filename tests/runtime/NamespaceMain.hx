using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class NamespaceMain {
	static function main():Void {
		// The constructors are `@:keep`: a plain build inlines a function called once and prunes it, leaving none to find.
		var compiler = new Compiler("stdlib");
		compiler.update("left/Item.hx",
			"package left; class Item { public var value:Int; @:keep public function new(value:Int):Void { this.value = value; } }");
		compiler.update("right/Item.hx",
			"package right; class Item { public var value:Int; @:keep public function new(value:Int):Void { this.value = value; } }");
		compiler.update("Main.hx",
			"package app; function main():Int { var left = new left.Item(10); var right = new right.Item(32); return left.value + right.value; }");
		var result = compiler.compile("Main");
		if (!result.artifact.hashLink().functionIndices.exists("left.Item.new")
			|| !result.artifact.hashLink().functionIndices.exists("right.Item.new"))
			throw "qualified nominal declarations collided";
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
