using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import sys.io.File;

/** Use a child VM: a signal must fail the test rather than terminate the test driver. */
class DynamicStringMain {
	static function main():Void {
		var compiler = configured();
		var source = File.getContent("tests/fixtures/dynamic-string-methods/Main.hx");
		for (incremental in [false, true]) {
			compiler.update("Main.hx", incremental ? StringTools.replace(source, "return 42;", "return 43;") : source);
			var result = compiler.compile("Main");
			var path = "out/dynamic-string-methods-" + (incremental ? "incremental" : "clean") + ".hl";
			File.saveBytes(path, result.artifact.hashLink().hashLinkBytes().flatten());
			var child = run(path), expected = incremental ? 43 : 42;
			if (child.status != expected)
				throw 'Dynamic String regression (incremental=$incremental): ${child.status}: ${child.output}';
		}
		compiler = configured();
		compiler.update("Main.hx", 'function main():Void { var object:Dynamic = {}; object.missing(); }');
		var result = compiler.compile("Main"),
			path = "out/dynamic-string-missing.hl";
		File.saveBytes(path, result.artifact.hashLink().hashLinkBytes().flatten());
		var missing = run(path);
		if (missing.status == 0 || missing.output.indexOf("Null access") < 0)
			throw 'Missing method must raise a normal null-access error: ${missing.status}: ${missing.output}';
		Sys.println("PASS: dynamic String methods and null-call errors, clean and incremental");
	}

	static function configured():Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({compatHaxe: true, nullSafety: [new NullSafetyRule("", Off)]});
		return compiler;
	}

	static function run(path:String):{status:Int, output:String} {
		var child = new sys.io.Process(Sys.getEnv("HAXEON_SDK") + "/bin/hl", [path]);
		var output = child.stdout.readAll().toString() + child.stderr.readAll().toString();
		var status = Needed.present(child.exitCode(), "child exit code");
		child.close();
		return {status: status, output: output};
	}
}
