using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/** Use a child VM: a signal must fail the test rather than terminate the test driver. */
class DynamicStringMain {
	static function main():Void {
		var compiler = configured();
		var source = HostFiles.readText("tests/fixtures/dynamic-string-methods/Main.hx");
		for (incremental in [false, true]) {
			compiler.update("Main.hx", incremental ? source.replace("return 42;", "return 43;") : source);
			var result = compiler.compile("Main");
			var path = "out/dynamic-string-methods-" + (incremental ? "incremental" : "clean") + ".hl";
			HostFiles.writeBytes(path, result.artifact.hashLink().hashLinkBytes().toBytes());
			var child = run(path), expected = incremental ? 43 : 42;
			if (child.status != expected)
				throw 'Dynamic String regression (incremental=$incremental): ${child.status}: ${child.output}';
		}
		compiler = configured();
		compiler.update("Main.hx", 'function main():Void { var object:Dynamic = {}; object.missing(); }');
		var result = compiler.compile("Main"),
			path = "out/dynamic-string-missing.hl";
		HostFiles.writeBytes(path, result.artifact.hashLink().hashLinkBytes().toBytes());
		var missing = run(path);
		if (missing.status == 0 || !missing.output.contains("Null access"))
			throw 'Missing method must raise a normal null-access error: ${missing.status}: ${missing.output}';
		println("PASS: dynamic String methods and null-call errors, clean and incremental");
	}

	static function configured():Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({compatHaxe: true, nullSafety: [new NullSafetyRule("", Off)]});
		return compiler;
	}

	static function run(path:String):{status:Int, output:String} {
		var child = ProcessStatus.start(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
		var output = ProcessStatus.readAll(ProcessStatus.output(child)).toString()
			+ ProcessStatus.readAll(ProcessStatus.errors(child)).toString();
		var status = Needed.present(ProcessStatus.wait(child), "child exit code");
		child.close();
		return {status: status, output: output};
	}
}
