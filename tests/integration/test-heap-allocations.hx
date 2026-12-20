#!/usr/bin/env haxeon
/**
 * `haxeon heap allocations` on an allocation census written here: a site is the innermost frame of the program's own code (past
 * the standard library, the runtime's `?` frames and generated `$...:` prefixes), `--top` limits each ranking, and a census of
 * the compiler is also summed by phase, which a program's census is not.
 */
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-heap-allocations';
	Files.removeTree(work).unwrap();
	Files.createDirectory(work).unwrap();

	var program = '$work/program.json';
	Files.writeText(program, '{"every": 1024, "types": ['
		+ '{"type": "Shape", "count": 3000, "bytes": 96000}, {"type": "String", "count": 1000, "bytes": 2097152}], "stacks": ['
		+ '{"frames": ["std.Array.push(Array.hx:1)", "$$split:app.Scene.add(Scene.hx:10)", "app.Main.main(Main.hx:3)"], '
		+ '"samples": 3, "bytes": 3145728}, '
		+ '{"frames": ["?", "app.Text.label(Text.hx:7)"], "samples": 1, "bytes": 1048576}, '
		+ '{"frames": ["std.String.add(String.hx:2)"], "samples": 1, "bytes": 1048576}]}').unwrap();
	expectReport([program], [
		"total: 4,000 allocations, 0.00 GiB; stack sample every 1,024 bytes; 3 distinct stacks",
		" 60.0%        3.0 MiB          3 samples  $split:app.Scene.add(Scene.hx:10)",
		" 20.0%        1.0 MiB          1 samples  app.Text.label(Text.hx:7)",
		" 20.0%        1.0 MiB          1 samples  std.String.add(String.hx:2)",
		" 75.0%          3,000        0.1 MiB  Shape",
		" 95.6%        2.0 MiB          1,000  String"
	], ["by compiler phase"]);
	expectReport([program, "--top", "1"],
		[" 60.0%        3.0 MiB          3 samples  $split:app.Scene.add(Scene.hx:10)"],
		["app.Text.label", "by compiler phase"]);

	var compiler = '$work/compiler.json';
	Files.writeText(compiler,
		'{"every": 1048576, "types": [{"type": "IrFunction", "count": 10, "bytes": 4194304}], "stacks": ['
		+ '{"frames": ["compiler.ir.gen.IrGenerator.emit(IrGenerator.hx:5)", "compiler.compilation.FrontendCompilation.run(F.hx:1)"], '
		+ '"samples": 3, "bytes": 3145728}, '
		+ '{"frames": ["compiler.types.typing.BodyTyper.body(BodyTyper.hx:9)"], "samples": 1, "bytes": 1048576}]}')
		.unwrap();
	expectReport([compiler], [
		" 75.0%        3.0 MiB          3 samples  frontend-other ir.gen.IrGenerator.emit(IrGenerator.hx:5)",
		"== sampled bytes by compiler phase ==", " 75.0%  frontend-other", " 25.0%  typing"
	], []);

	var log = '$work/missing.log';
	if (Script.run(Script.haxeon(), ["heap", "allocations", '$work/none.json'], {log: log}) == 0
		|| Files.readText(log).unwrap().indexOf("No allocation census at") < 0)
		Script.fail('FAIL: a missing census was not reported:\n${Files.readText(log).unwrap()}');
	println("PASS: haxeon heap allocations ranks sites past library frames, limits rankings, and sums a compiler's by phase");
}

function expectReport(arguments:Array<String>, present:Array<String>, absent:Array<String>):Void {
	var report = Script.output(Script.haxeon(), ["heap", "allocations"].concat(arguments)), lines = report.split("\n");
	for (line in present)
		if (lines.indexOf(line) < 0)
			Script.fail('FAIL: haxeon heap allocations ${arguments.join(" ")} has no line\n$line\nin\n$report');
	for (text in absent)
		if (report.indexOf(text) >= 0)
			Script.fail('FAIL: haxeon heap allocations ${arguments.join(" ")} mentions "$text":\n$report');
}
