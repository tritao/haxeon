#!/usr/bin/env haxeon
/**
 * `haxeon check`, `haxeon test` and `haxeon clean` on a project: a check reports a type error and a missing entry point
 * (status 1) and writes no module, then passes once they are fixed; `test` builds and runs the project in tests (a haxeon.toml
 * beside the root's haxeon.json), 0 when it passes and 1 when it fails, and names the file it looked for when there is none; `clean` removes the project's and its tests'
 * build directories and nothing else. Each command has its own help.
 */
import haxe.io.Path;
import std.script.Script;
import sys.FileSystem;
import sys.io.File;

function main() {
	var root = Path.directory(Path.directory(Script.directory())),
		suiteOut = Sys.getEnv("HAXEON_SUITE_OUT"),
		work = Path.join([
			suiteOut == null || suiteOut == "" ? Path.join([root, "out"]) : suiteOut,
			"test-project-verbs"
		]);
	if (FileSystem.exists(work))
		Script.check("cmake", ["-E", "rm", "-rf", work]);
	for (directory in ["src", "tests/src"])
		FileSystem.createDirectory(Path.join([work, directory]));
	write(work, "haxeon.json",
		'{"version": 1, "package": {"name": "verbs"}, "entry": "Main", "sourceRoots": ["src"], "target": "host"}\n');
	write(work, "src/Main.hx", "function main():Int {\n\tvar x:Int = \"text\";\n\treturn 0;\n}\n");
	write(work, "notes.txt", "kept\n");

	for (command in ["check", "test", "clean"]) {
		var help = Path.join([work, command + "-help.log"]);
		expectStatus(haxeon([command, "--help"], work, help), 0, help, 'haxeon $command --help');
		if (File.getContent(help).indexOf('Usage: haxeon $command') < 0)
			Script.fail('FAIL: haxeon $command --help printed:\n${File.getContent(help)}');
	}

	var log = Path.join([work, "check-error.log"]);
	expectStatus(haxeon(["check"], work, log), 1, log, "a check of a type error");
	if (File.getContent(log).indexOf("src/Main.hx:2:") < 0)
		Script.fail('FAIL: the check did not report the type error; its log:\n${File.getContent(log)}');
	if (FileSystem.exists(Path.join([work, "build", "host", "main.hl"])))
		Script.fail("FAIL: a check wrote a module");
	// A check requires the entry point, as a build does.
	write(work, "src/Main.hx", "function notMain():Int return 0;\n");
	log = Path.join([work, "check-entry.log"]);
	expectStatus(haxeon(["check"], work, log), 1, log, "a check of a program without main");
	if (File.getContent(log).indexOf("entry point") < 0)
		Script.fail('FAIL: the check did not report the missing entry point; its log:\n${File.getContent(log)}');
	write(work, "src/Main.hx", "function main():Int return 0;\n");
	log = Path.join([work, "check.log"]);
	expectStatus(haxeon(["check"], work, log), 0, log, "a check of a correct program");
	// A build compiles a dependency package whole, as its own unit, so a check types it whole too: an error in a module the entry
	// never reaches fails both.
	var dependent = Path.join([work, "dependent"]), library = Path.join([work, "library"]);
	write(library, "haxeon.json", '{"version": 1, "package": {"name": "library"}, "sourceRoots": ["src"]}\n');
	write(library, "src/library/Unused.hx", "package library;\n\nfunction broken():Int return \"text\";\n");
	write(dependent, "haxeon.json",
		'{"version": 1, "package": {"name": "dependent"}, "entry": "Main", "sourceRoots": ["src"], '
		+ '"target": "host", "dependencies": {"library": {"path": "../library"}}}\n');
	write(dependent, "src/Main.hx", "function main():Int return 0;\n");
	for (command in ["check", "build"]) {
		log = Path.join([work, 'dependency-$command.log']);
		expectStatus(haxeon([command], dependent, log), 1, log, 'a $command of a dependency with an unreached error');
		if (File.getContent(log).indexOf("library/Unused.hx:3:") < 0)
			Script.fail('FAIL: the $command did not report the unreached module\'s error; its log:\n${File.getContent(log)}');
	}
	log = Path.join([work, "check-options.log"]);
	expectStatus(haxeon(["check", "--watch"], work, log), 2, log, "a check with a build-only option");

	log = Path.join([work, "no-tests.log"]);
	expectStatus(haxeon(["test"], work, log), 1, log, "test without a tests project");
	if (File.getContent(log).indexOf(Path.join(["tests", "haxeon.toml"])) < 0)
		Script.fail('FAIL: test without tests did not name tests/haxeon.toml; its log:\n${File.getContent(log)}');
	write(work, "tests/haxeon.toml",
		'version = 1\nentry = "TestMain"\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	// The tests fail when given arguments, so one project shows both outcomes.
	write(work, "tests/src/TestMain.hx",
		"function main():Int {\n\tSys.println(\"ran \" + Sys.args().length);\n\treturn Sys.args().length == 0 ? 0 : 3;\n}\n");
	log = Path.join([work, "test-pass.log"]);
	expectStatus(haxeon(["test"], work, log), 0, log, "passing tests");
	if (File.getContent(log).indexOf("ran 0") < 0)
		Script.fail('FAIL: the tests did not run; the log:\n${File.getContent(log)}');
	log = Path.join([work, "test-fail.log"]);
	expectStatus(haxeon(["test", "--", "fail"], work, log), 1, log, "failing tests");
	verifyDiscoveredTests(work);

	expectStatus(haxeon(["build"], work, Path.join([work, "build.log"])), 0, Path.join([work, "build.log"]),
		"the build");
	verifyEmbeddedText(work);
	log = Path.join([work, "clean.log"]);
	expectStatus(haxeon(["clean"], work, log), 0, log, "clean");
	for (removed in ["build", "tests/build"])
		if (FileSystem.exists(Path.join([work, removed])))
			Script.fail('FAIL: clean left $removed');
	for (kept in ["haxeon.json", "src/Main.hx", "notes.txt", "tests/haxeon.toml"])
		if (!FileSystem.exists(Path.join([work, kept])))
			Script.fail('FAIL: clean removed $kept');
	Sys.println("PASS: check, test and clean work on a project");
}

/** A tests project that names no entry: `haxeon test` runs the functions its sources mark @:test (ADR 0007, section 23). */
function verifyDiscoveredTests(work:String):Void {
	write(work, "tests/haxeon.toml",
		'version = 1\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	FileSystem.deleteFile(Path.join([work, "tests/src/TestMain.hx"]));
	write(work, "tests/src/checks/Arithmetic.hx", "package checks;\n\nimport std.test.Expect;\n\n"
		+ "@:test function addsNumbers():Void\n\tExpect.equal(20 + 22, 42);\n\n"
		+ "@:test function catchesAMistake():Void {\n\tExpect.equal(2 + 2, 5);\n\tExpect.that(true);\n}\n\n"
		+ "function helper():Int\n\treturn 1;\n");
	var log = Path.join([work, "discovered-fail.log"]);
	expectStatus(haxeon(["test"], work, log), 1, log, "discovered tests with a failure");
	var output = File.getContent(log);
	if (output.indexOf("FAIL checks.Arithmetic.catchesAMistake") < 0
		|| output.indexOf("Arithmetic.hx:9: expected 5, got 4") < 0
		|| output.indexOf("1 passed, 1 failed") < 0 || output.indexOf("FAIL checks.Arithmetic.addsNumbers") >= 0)
		Script.fail('FAIL: the discovered tests did not report the failing one where it failed; its log:\n$output');
	log = Path.join([work, "discovered-filter.log"]);
	expectStatus(haxeon(["test", "--", "--filter", "adds"], work, log), 0, log, "a filtered test run");
	if (File.getContent(log).indexOf("1 passed, 0 failed") < 0)
		Script.fail('FAIL: --filter did not run only the matching test; its log:\n${File.getContent(log)}');
	write(work, "tests/src/checks/Arguments.hx", "package checks;\n\n@:test function takesOne(value:Int):Void {}\n");
	log = Path.join([work, "discovered-arguments.log"]);
	expectStatus(haxeon(["test"], work, log), 2, log, "a test that takes an argument");
	if (File.getContent(log).indexOf('test "takesOne" takes arguments') < 0)
		Script.fail('FAIL: a test taking an argument was not reported; its log:\n${File.getContent(log)}');
	FileSystem.deleteFile(Path.join([work, "tests/src/checks/Arguments.hx"]));
	// A source root holding the build directory would claim the written entry under another name.
	write(work, "tests/haxeon.toml",
		'version = 1\nsourceRoots = ["."]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	log = Path.join([work, "discovered-root.log"]);
	expectStatus(haxeon(["test"], work, log), 2, log, "a source root holding the build directory");
	if (File.getContent(log).indexOf("holds the build directory") < 0)
		Script.fail('FAIL: a source root holding the build directory was not reported; its log:\n${File.getContent(log)}');
	write(work, "tests/haxeon.toml",
		'version = 1\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	// A test in a branch the build leaves out is not one: the entry would call a function that is not compiled.
	write(work, "tests/src/checks/Conditional.hx", "package checks;\n\nimport std.test.Expect;\n\n#if wasm\n"
		+ "@:test function onWasm():Void\n\tExpect.fail(\"compiled for Wasm\");\n#else\n"
		+ "@:test function onHost():Void\n\tExpect.that(true);\n#end\n");
	log = Path.join([work, "discovered-conditional.log"]);
	expectStatus(haxeon(["test", "--", "--filter", "Conditional"], work, log), 0, log, "a test under #if");
	if (File.getContent(log).indexOf("1 passed, 0 failed") < 0)
		Script.fail('FAIL: a test in an inactive branch was discovered; its log:\n${File.getContent(log)}');
	// On Wasm the other branch is the test, Node runs the module, and the filter is written into it.
	write(work, "tests/src/checks/Conditional.hx", "package checks;\n\nimport std.test.Expect;\n\n#if wasm\n"
		+ "@:test function onWasm():Void\n\tExpect.that(true);\n#else\n"
		+ "@:test function onHost():Void\n\tExpect.fail(\"compiled for the host\");\n#end\n");
	for (target in ["wasm32", "wasm-gc"]) {
		log = Path.join([work, 'discovered-$target.log']);
		expectStatus(haxeon(["test", "--target", target, "--no-inline", "--", "--filter", "Conditional"], work, log), 0,
			log, 'the tests on $target');
		if (File.getContent(log).indexOf("1 passed, 0 failed") < 0)
			Script.fail('FAIL: the Wasm branch\'s test did not run alone on $target; its log:\n${File.getContent(log)}');
	}
	FileSystem.deleteFile(Path.join([work, "tests/src/checks/Conditional.hx"]));
	// A test that outlives --timeout ends the run, named; it would end on its own, so a missed timeout cannot hang this.
	write(work, "tests/src/checks/Slow.hx", "package checks;\n\nimport std.time.Instant;\n\n"
		+ "@:test function spins():Void {\n\tvar start = Instant.now();\n\twhile (start.elapsed() < 20.0) {}\n}\n");
	log = Path.join([work, "discovered-timeout.log"]);
	expectStatus(haxeon(["test", "--", "--timeout", "1", "--filter", "spins"], work, log), 1, log,
		"a test past its time");
	if (File.getContent(log).indexOf("FAIL checks.Slow.spins\n  timed out after 1 s") < 0)
		Script.fail('FAIL: a test past --timeout was not reported as timed out; its log:\n${File.getContent(log)}');
	FileSystem.deleteFile(Path.join([work, "tests/src/checks/Slow.hx"]));
}

function verifyEmbeddedText(work:String):Void {
	var log = Path.join([work, "embed.log"]);
	write(work, "src/Main.hx",
		'class Main { static final text = Embed.text("message.txt"); static function main():Void Sys.println(text); }');
	write(work, "src/message.txt", "first é");
	expectStatus(haxeon(["run"], work, log), 0, log, "run with embedded text");
	if (File.getContent(log).indexOf("first é") < 0)
		Script.fail("FAIL: the first embedded message did not reach the program");
	write(work, "src/message.txt", "second λ");
	expectStatus(haxeon(["run"], work, log), 0, log, "run after editing only embedded text");
	if (File.getContent(log).indexOf("second λ") < 0)
		Script.fail("FAIL: changing the embedded file did not rebuild the program");

	File.saveBytes(Path.join([work, "src/message.txt"]), haxe.io.Bytes.ofHex("eda080"));
	expectStatus(haxeon(["check"], work, log), 1, log, "invalid embedded UTF-8");
	if (File.getContent(log).indexOf("not valid UTF-8") < 0)
		Script.fail("FAIL: the invalid UTF-8 diagnostic was missing");
	FileSystem.deleteFile(Path.join([work, "src/message.txt"]));
	expectStatus(haxeon(["check"], work, log), 1, log, "missing embedded file");
	if (File.getContent(log).indexOf("Could not read embedded text") < 0)
		Script.fail("FAIL: the missing embedded file diagnostic was missing");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${File.getContent(log)}');

function write(directory:String, path:String, content:String):Void {
	var file = Path.join([directory, path]);
	FileSystem.createDirectory(Path.directory(file));
	File.saveContent(file, content);
}
