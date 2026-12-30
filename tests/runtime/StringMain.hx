using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import sys.io.File;

class StringMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		// Haxe's integer String API, which counts UTF-16 units, is what this checks.
		compiler.options = new CompileOptions({compatHaxe: true});
		compiler.update("Main.hx",
			'function main():Int { var text = "hello " + "world"; trace(text); var found = text.utf8Bytes().indexOf("world"); var piece = text.utf8Bytes().drop(6); if (piece == "world") return text.byteLength() + found + piece.byteLength() + 20; return 0; }');
		var result = compiler.compile("Main");
		File.saveBytes(Sys.args()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
