import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import std.code.LoadedModule;
import std.thread.Mutex;
import std.thread.Thread;
import std.time.Clock;

class Completion {
	public var done:Bool = false;
	public var build:Null<CompileResult>;
	public var error:Null<String>;
	public var mutex:Mutex = new Mutex();
	public function new() {}
}

function main():Int {
	// The standard library to compile with, which the test gives: the program runs in its project's directory.
	var compiler = new Compiler(std.process.Environment.arguments()[0]);
	compiler.enablePublicationTracking();
	compiler.update("Helper.hx", "class Helper { public static function answer(value:Int = 42):Int return value; }");
	compiler.update("Probe.hx",
		"class Box { public static function answer():Int return 42; } function main():Int return Box.answer() + Helper.answer(0);");
	var build = compiler.compile("Probe");
	var module = LoadedModule.load(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(build.artifact)).toBytes(),
		BackendArtifacts.hashLink(build.artifact).runtimeIdentity).unwrap();
	var id = module.functionId("Probe.main");
	if (id == null)
		throw new std.Exception("compiled entry has no stable function ID");
	var answer = module.callInt(id);
	module.dispose();
	compiler.acknowledgePublication(build.revision);
	if (answer != 42)
		throw new std.Exception("embedded compiler/runtime returned the wrong answer");
	compiler.update("Probe.hx",
		"class Box { public static function answer():Int return 43; } function main():Int return Box.answer() + Helper.answer(0);");
	var completion = new Completion();
	Thread.spawn("compile", () -> {
		try {
			var generated = compiler.compile("Probe");
			completion.mutex.acquire();
			completion.build = generated;
		} catch (error:std.Exception) {
			completion.mutex.acquire();
			completion.error = error.message;
		}
		completion.done = true;
		completion.mutex.release();
	});
	var waited = 0;
	while (true) {
		completion.mutex.acquire();
		var done = completion.done;
		completion.mutex.release();
		if (done)
			break;
		if (waited++ > 10000)
			throw new std.Exception("incremental compiler thread timed out");
		Clock.sleep(0.001);
	}
	if (completion.error != null)
		throw new std.Exception(completion.error);
	var next = completion.build;
	if (next == null)
		throw new std.Exception("incremental thread produced no compile result");
	var replacement =
		LoadedModule.load(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(next.artifact)).toBytes(),
		BackendArtifacts.hashLink(next.artifact).runtimeIdentity).unwrap();
	var nextId = replacement.functionId("Probe.main");
	if (nextId == null)
		throw new std.Exception("incremental entry lost its function ID");
	var updated = replacement.callInt(nextId);
	replacement.dispose();
	if (updated != 43)
		throw new std.Exception("incremental guest code did not update");
	println("PASS: package embeds compiler and executes incremental generated code");
	return 0;
}
