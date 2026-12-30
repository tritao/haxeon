using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class InstanceModuleMain {
	static function main():Void {
		// The methods are `@:keep`: a plain build inlines a function called once and prunes it, leaving none to find.
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			"class Box { public var value:Int = 40; @:keep public function new(value:Int) { this.value = this.value + value; } @:keep public function get():Int { return this.value; } } function main():Int { var box = new Box(2); return box.get(); }");
		var result = compiler.compile("Main");
		if (!result.artifact.hashLink().functionIndices.exists("Box.new")
			|| !result.artifact.hashLink().functionIndices.exists("Box.get"))
			throw "Incremental compiler did not retain instance methods";
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
		println("PASS: incremental instance class compiled");
	}
}
