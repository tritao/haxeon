#!/usr/bin/env haxeon
/**
 * `haxeon check`, `haxeon test` and `haxeon clean` on a project: a check reports a type error and a missing entry point
 * (status 1) and writes no module, then passes once they are fixed; `test` builds and runs the project in tests (a haxeon.toml
 * beside the root's haxeon.toml), 0 when it passes and 1 when it fails, and names the file it looked for when there is none; `clean` removes the project's and its tests'
 * build directories and nothing else. Each command has its own help.
 */
import std.encoding.Hex;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-project-verbs';
	Files.removeTree(work).unwrap();
	for (directory in ["src", "tests/src"])
		Files.createDirectory('$work/$directory').unwrap();
	write(work, "haxeon.toml",
		'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs"\n');
	write(work, "src/Main.hx", "function main():Int {\n\tvar x:Int = \"text\";\n\treturn 0;\n}\n");
	write(work, "notes.txt", "kept\n");

	for (command in ["check", "test", "clean"]) {
		var help = '$work/$command-help.log';
		expectStatus(haxeon([command, "--help"], work, help), 0, help, 'haxeon $command --help');
		if (Files.readText(help).unwrap().indexOf('Usage: haxeon $command') < 0)
			Script.fail('FAIL: haxeon $command --help printed:\n${Files.readText(help).unwrap()}');
	}

	var log = '$work/check-error.log';
	expectStatus(haxeon(["check"], work, log), 1, log, "a check of a type error");
	if (Files.readText(log).unwrap().indexOf("src/Main.hx:2:") < 0)
		Script.fail('FAIL: the check did not report the type error; its log:\n${Files.readText(log).unwrap()}');
	if (exists('$work/build/host/main.hl'))
		Script.fail("FAIL: a check wrote a module");
	// A check requires the entry point, as a build does.
	write(work, "src/Main.hx", "function notMain():Int return 0;\n");
	log = '$work/check-entry.log';
	expectStatus(haxeon(["check"], work, log), 1, log, "a check of a program without main");
	if (Files.readText(log).unwrap().indexOf("entry point") < 0)
		Script.fail('FAIL: the check did not report the missing entry point; its log:\n${Files.readText(log).unwrap()}');
	write(work, "src/Main.hx", "function main():Int return 0;\n");
	log = '$work/check.log';
	expectStatus(haxeon(["check"], work, log), 0, log, "a check of a correct program");
	// A build compiles a dependency package whole, as its own unit, so a check types it whole too: an error in a module the entry
	// never reaches fails both.
	var dependent = '$work/dependent', library = '$work/library';
	write(library, "haxeon.toml", 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "library"\n');
	write(library, "src/library/Unused.hx", "package library;\n\nfunction broken():Int return \"text\";\n");
	write(dependent, "haxeon.toml",
		'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "dependent"\n\n'
		+ '[dependencies]\nlibrary = { path = "../library" }\n');
	write(dependent, "src/Main.hx", "function main():Int return 0;\n");
	for (command in ["check", "build"]) {
		log = '$work/dependency-$command.log';
		expectStatus(haxeon([command], dependent, log), 1, log, 'a $command of a dependency with an unreached error');
		if (Files.readText(log).unwrap().indexOf("library/Unused.hx:3:") < 0)
			Script.fail('FAIL: the $command did not report the unreached module\'s error; its log:\n${Files.readText(log).unwrap()}');
	}
	log = '$work/check-options.log';
	expectStatus(haxeon(["check", "--watch"], work, log), 2, log, "a check with a build-only option");

	log = '$work/no-tests.log';
	expectStatus(haxeon(["test"], work, log), 1, log, "test without a tests project");
	if (Files.readText(log).unwrap().indexOf("tests/haxeon.toml") < 0)
		Script.fail('FAIL: test without tests did not name tests/haxeon.toml; its log:\n${Files.readText(log).unwrap()}');
	write(work, "tests/haxeon.toml",
		'version = 1\nentry = "TestMain"\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	// The tests fail when given arguments, so one project shows both outcomes.
	write(work, "tests/src/TestMain.hx",
		"function main():Int {\n\tvar arguments = std.process.Environment.arguments();\n\tprintln(\"ran \" + arguments.length);\n\treturn arguments.length == 0 ? 0 : 3;\n}\n");
	log = '$work/test-pass.log';
	expectStatus(haxeon(["test"], work, log), 0, log, "passing tests");
	if (Files.readText(log).unwrap().indexOf("ran 0") < 0)
		Script.fail('FAIL: the tests did not run; the log:\n${Files.readText(log).unwrap()}');
	log = '$work/test-fail.log';
	expectStatus(haxeon(["test", "--", "fail"], work, log), 1, log, "failing tests");
	verifyDiscoveredTests(work);

	expectStatus(haxeon(["build"], work, '$work/build.log'), 0, '$work/build.log',
		"the build");
	verifyEmbeddedText(work);
	log = '$work/clean.log';
	expectStatus(haxeon(["clean"], work, log), 0, log, "clean");
	for (removed in ["build", "tests/build"])
		if (exists('$work/$removed'))
			Script.fail('FAIL: clean left $removed');
	for (kept in ["haxeon.toml", "src/Main.hx", "notes.txt", "tests/haxeon.toml"])
		if (!exists('$work/$kept'))
			Script.fail('FAIL: clean removed $kept');
	println("PASS: check, test and clean work on a project");
}

/** A tests project that names no entry: `haxeon test` runs the functions its sources mark @:test (ADR 0007, section 23). */
function verifyDiscoveredTests(work:String):Void {
	write(work, "tests/haxeon.toml",
		'version = 1\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	Files.delete('$work/tests/src/TestMain.hx').unwrap();
	write(work, "tests/src/checks/Arithmetic.hx", "package checks;\n\nimport std.test.Expect;\n\n"
		+ "@:test function addsNumbers():Void\n\tExpect.equal(20 + 22, 42);\n\n"
		+ "@:test function catchesAMistake():Void {\n\tExpect.equal(2 + 2, 5);\n\tExpect.that(true);\n}\n\n"
		+ "function helper():Int\n\treturn 1;\n");
	var log = '$work/discovered-fail.log';
	expectStatus(haxeon(["test"], work, log), 1, log, "discovered tests with a failure");
	var output = Files.readText(log).unwrap();
	if (output.indexOf("FAIL checks.Arithmetic.catchesAMistake") < 0
		|| output.indexOf("Arithmetic.hx:9: expected 5, got 4") < 0
		|| output.indexOf("1 passed, 1 failed") < 0 || output.indexOf("FAIL checks.Arithmetic.addsNumbers") >= 0)
		Script.fail('FAIL: the discovered tests did not report the failing one where it failed; its log:\n$output');
	log = '$work/discovered-filter.log';
	expectStatus(haxeon(["test", "--", "--filter", "adds"], work, log), 0, log, "a filtered test run");
	if (Files.readText(log).unwrap().indexOf("1 passed, 0 failed") < 0)
		Script.fail('FAIL: --filter did not run only the matching test; its log:\n${Files.readText(log).unwrap()}');
	write(work, "tests/src/checks/Arguments.hx", "package checks;\n\n@:test function takesOne(value:Int):Void {}\n");
	log = '$work/discovered-arguments.log';
	expectStatus(haxeon(["test"], work, log), 2, log, "a test that takes an argument");
	if (Files.readText(log).unwrap().indexOf('test "takesOne" takes arguments') < 0)
		Script.fail('FAIL: a test taking an argument was not reported; its log:\n${Files.readText(log).unwrap()}');
	Files.delete('$work/tests/src/checks/Arguments.hx').unwrap();
	// A source root holding the build directory would claim the written entry under another name.
	write(work, "tests/haxeon.toml",
		'version = 1\nsourceRoots = ["."]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	log = '$work/discovered-root.log';
	expectStatus(haxeon(["test"], work, log), 2, log, "a source root holding the build directory");
	if (Files.readText(log).unwrap().indexOf("holds the build directory") < 0)
		Script.fail('FAIL: a source root holding the build directory was not reported; its log:\n${Files.readText(log).unwrap()}');
	write(work, "tests/haxeon.toml",
		'version = 1\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "verbs-tests"\n');
	// A test in a branch the build leaves out is not one: the entry would call a function that is not compiled.
	write(work, "tests/src/checks/Conditional.hx", "package checks;\n\nimport std.test.Expect;\n\n#if wasm\n"
		+ "@:test function onWasm():Void\n\tExpect.fail(\"compiled for Wasm\");\n#else\n"
		+ "@:test function onHost():Void\n\tExpect.that(true);\n#end\n");
	log = '$work/discovered-conditional.log';
	expectStatus(haxeon(["test", "--", "--filter", "Conditional"], work, log), 0, log, "a test under #if");
	if (Files.readText(log).unwrap().indexOf("1 passed, 0 failed") < 0)
		Script.fail('FAIL: a test in an inactive branch was discovered; its log:\n${Files.readText(log).unwrap()}');
	// On Wasm the other branch is the test, Node runs the module, and the filter is written into it.
	write(work, "tests/src/checks/Conditional.hx", "package checks;\n\nimport std.test.Expect;\n\n#if wasm\n"
		+ "@:test function onWasm():Void\n\tExpect.that(true);\n#else\n"
		+ "@:test function onHost():Void\n\tExpect.fail(\"compiled for the host\");\n#end\n");
	for (target in ["wasm32", "wasm-gc"]) {
		log = '$work/discovered-$target.log';
		expectStatus(haxeon(["test", "--target", target, "--no-inline", "--", "--filter", "Conditional"], work, log), 0,
			log, 'the tests on $target');
		if (Files.readText(log).unwrap().indexOf("1 passed, 0 failed") < 0)
			Script.fail('FAIL: the Wasm branch\'s test did not run alone on $target; its log:\n${Files.readText(log).unwrap()}');
	}
	Files.delete('$work/tests/src/checks/Conditional.hx').unwrap();
	// A test that outlives --timeout ends the run, named; it would end on its own, so a missed timeout cannot hang this.
	write(work, "tests/src/checks/Slow.hx", "package checks;\n\nimport std.time.Instant;\n\n"
		+ "@:test function spins():Void {\n\tvar start = Instant.now();\n\twhile (start.elapsed() < 20.0) {}\n}\n");
	log = '$work/discovered-timeout.log';
	expectStatus(haxeon(["test", "--", "--timeout", "1", "--filter", "spins"], work, log), 1, log,
		"a test past its time");
	if (Files.readText(log).unwrap().indexOf("FAIL checks.Slow.spins\n  timed out after 1 s") < 0)
		Script.fail('FAIL: a test past --timeout was not reported as timed out; its log:\n${Files.readText(log).unwrap()}');
	Files.delete('$work/tests/src/checks/Slow.hx').unwrap();
}

function verifyEmbeddedText(work:String):Void {
	var log = '$work/embed.log';
	write(work, "src/Main.hx",
		'class Main { static final text = Embed.text("message.txt"); static function main():Void println(text); }');
	write(work, "src/message.txt", "first é");
	expectStatus(haxeon(["run"], work, log), 0, log, "run with embedded text");
	if (Files.readText(log).unwrap().indexOf("first é") < 0)
		Script.fail("FAIL: the first embedded message did not reach the program");
	write(work, "src/message.txt", "second λ");
	expectStatus(haxeon(["run"], work, log), 0, log, "run after editing only embedded text");
	if (Files.readText(log).unwrap().indexOf("second λ") < 0)
		Script.fail("FAIL: changing the embedded file did not rebuild the program");

	Files.write('$work/src/message.txt', Hex.decode("eda080").unwrap()).unwrap();
	expectStatus(haxeon(["check"], work, log), 1, log, "invalid embedded UTF-8");
	if (Files.readText(log).unwrap().indexOf("not valid UTF-8") < 0)
		Script.fail("FAIL: the invalid UTF-8 diagnostic was missing");
	Files.delete('$work/src/message.txt').unwrap();
	expectStatus(haxeon(["check"], work, log), 1, log, "missing embedded file");
	if (Files.readText(log).unwrap().indexOf("Could not read embedded text") < 0)
		Script.fail("FAIL: the missing embedded file diagnostic was missing");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${Files.readText(log).unwrap()}');

function write(directory:String, path:String, content:String):Void {
	var file = Path.of(directory).join(path);
	Files.createDirectory(file.parent() ?? Path.of(".")).unwrap();
	Files.writeText(file, content).unwrap();
}

/** Whether something is at `path`. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();
