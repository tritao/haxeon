#!/usr/bin/env haxeon
/**
 * The project CLI as a user meets it, on every platform: `fmt` of HXON documents, in files and on standard input, `create` of a console project (with a package name), `doctor`,
 * `platforms`, a host build, a wasm32 build (a module with Wasm's magic), `run` (the program's own status), and an Android
 * project, in a directory whose path has spaces, whose generated Gradle inputs and assets are prepared without an Android
 * toolchain. It is the haxeon-cli suite, and on Windows a CI step of its own (scripts/haxeon.ps1).
 */
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.regex.Regex;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-haxeon-cli';
	Files.removeTree(work).unwrap();
	// Runs a command in `directory`, its output in the test's own directory, and stops the test when it fails.
	function haxeon(arguments:Array<String>, directory:String, name:String):Void
		Script.check(Script.haxeon(), arguments, {cwd: directory, log: '$work/$name.log'});
	var project = '$work/console';
	Files.createDirectory(project).unwrap();

	haxeon(["create", ".", "--template", "console"], project, "create");
	if (!Regex.compile('(?m)^\\[package\\]\\s*\\r?\\nname\\s*=\\s*"[^"]+"').unwrap()
		.isMatch(Files.readText('$project/haxeon.toml').unwrap()))
		Script.fail("FAIL: haxeon create did not write a non-empty package name");
	Files.writeText('$project/src/Main.hx',
		"function main():Int {\n\t#if wasm\n\treturn 0;\n\t#else\n\treturn std.process.Environment.arguments().length == 1 ? 42 : 43;\n\t#end\n}\n")
		.unwrap();
	haxeon(["doctor"], project, "doctor");
	haxeon(["platforms"], project, "platforms");
	haxeon(["build"], project, "build");
	expectFile('$project/build/host/main.hl');
	haxeon(["build", "--target", "wasm32"], project, "build-wasm32");
	var wasm = '$project/build/wasm32/main.wasm';
	expectFile(wasm);
	if (Files.read(wasm).unwrap().sub(0, 4).toHex() != "0061736d")
		Script.fail('FAIL: $wasm does not start with the Wasm magic');

	var android = '$work/with spaces/android-project';
	Files.createDirectory(android).unwrap();
	haxeon(["create", ".", "--platforms", "android"], android, "create-android");
	var generated = '$android/build/generated/android';
	haxeon([
		"build", "--target", "android", "--project", android, "--gradle-inputs", '$generated/inputs.properties'
	], work, "build-android");
	for (artifact in ["app.hl", "app.hli", "app.hcs"])
		expectFile('$generated/assets/$artifact');
	expectText('$generated/inputs.properties', "id=com.example.android_project");
	expectText('$generated/haxeon.cmake', "HAXEON_APP_ID");
	var plan = Script.output(Script.haxeon(), ["build", "--target", "android", "--project", android, "--plan"],
		{cwd: work});
	if (!plan.contains("app.hl.hcs"))
		Script.fail("FAIL: the Android build plan does not name app.hl.hcs");
	var gradle = Regex.compile("(?m)^gradle=(.*)$").unwrap()
		.find(Files.readText('$root/native/android/versions.txt').unwrap())?.group(1);
	if (gradle == null)
		Script.fail("FAIL: native/android/versions.txt names no gradle version");
	expectText('$generated/runner/gradle/wrapper/gradle-wrapper.properties',
		'/gradle-${gradle.trim()}-bin.zip');

	var log = '$work/run.log',
		status = Script.run(Script.haxeon(), [
			"run",
			"--project",
			project,
			"--",
			"hello"
		],
			{cwd: work, log: log});
	if (status != 42)
		Script.fail('FAIL: haxeon run returned $status, expected 42; its log:\n${Files.readText(log).unwrap()}');
	checkLongCommandLine(work);
	checkFormat(work);
	println("PASS: project CLI create, doctor, target listing, host run, wasm32 build, Android asset generation, and formatting of HXON");
}

/**
 * A build whose compiler command line is longer than the 32767 characters Windows starts a process with, without a compile
 * server, which takes the arguments over a socket: the compiler gets them in a response file.
 */
function checkLongCommandLine(work:String):Void {
	var project = '$work/with spaces/long-command-line';
	Files.createDirectory(project).unwrap();
	Script.check(Script.haxeon(), ["create", ".", "--template", "console"],
		{cwd: project, log: '$work/create-long.log'});
	var padding = "0123456789012345678901234567890123456789012345678901234567890123456789",
		defines = [for (index in 0...600) '"long_define_${index}_$padding"'],
		manifest = Files.readText('$project/haxeon.toml').unwrap();
	Files.writeText('$project/haxeon.toml', 'defines = [${defines.join(", ")}]\n' + manifest)
		.unwrap();
	Files.writeText('$project/src/Main.hx',
		'function main():Int {\n\t#if long_define_599_$padding\n\treturn 42;\n\t#else\n\treturn 1;\n\t#end\n}\n')
		.unwrap();
	var log = '$work/run-long.log',
		status = Script.run(Script.haxeon(), ["run"],
			{cwd: project, log: log, env: ["HAXEON_COMPILER_SERVER" => "0"]});
	if (status != 42)
		Script.fail('FAIL: haxeon run of the long command line returned $status, expected 42; its log:\n'
			+ Files.readText(log).unwrap());
}

/** `haxeon fmt` of HXON: what it writes, and the exit status that says what it found. */
function checkFormat(work:String):Void {
	var directory = '$work/hxon',
		house = '$directory/house.hxon',
		loose = "house   \"One\" {\n  sizes=[1,2,]\n}\n",
		tidy = "house \"One\" { sizes = [1,2] }\n";
	Files.createDirectory(directory).unwrap();
	Files.writeText(house, loose).unwrap();
	Files.writeText('$directory/broken.hxon', "house \"One\" {\n  width = \n}\n").unwrap();
	function expect(arguments:Array<String>, input:String, status:Int, stdout:String, ?stderr:String):Void {
		var child = std.process.Command(Script.haxeon()).args(["fmt"].concat(arguments)).directory(directory)
			.stdin(Pipe).stdout(Pipe).stderr(Pipe).spawn().unwrap();
		var source = child.stdin;
		if (source != null) {
			_ = source.writeText(input);
			source.close();
		}
		var output = child.waitForOutput().unwrap(),
			code = switch output.status {
				case Exited(code): code;
				case Signaled(signal): -signal;
			};
		// A line ends as the system ends it.
		var written = output.stdoutText().split("\r\n").join("\n");
		if (code != status || written != stdout || stderr != null
			&& !output.stderrText().contains(stderr))
			Script.fail('FAIL: haxeon fmt ${arguments.join(" ")} returned $code, expected $status; it wrote\n'
				+ output.stdoutText() + output.stderrText());
	}
	expect(["--check", "house.hxon"], "", 1, "Would reformat house.hxon\n");
	if (Files.readText(house).unwrap() != loose)
		Script.fail("FAIL: haxeon fmt --check wrote house.hxon");
	expect(["house.hxon"], "", 0, "");
	if (Files.readText(house).unwrap() != tidy)
		Script.fail('FAIL: haxeon fmt wrote ${Files.readText(house).unwrap()}');
	expect(["--check", "house.hxon"], "", 0, "");
	expect(["--check", "broken.hxon"], "", 2, "", "Cannot format broken.hxon: Line 3, column 1");
	expect(["--stdin", "unsaved.hxon"], loose, 0, tidy);
	expect(["--stdin", "--check", "unsaved.hxon"], loose, 1, "");
	expect(["--stdin", "--check", "unsaved.hxon"], tidy, 0, "");
	expect(["--stdin", "unsaved.hxon"], "house {", 2, "", "Cannot format unsaved.hxon: Line 1");
	expect(["--stdin"], "function  f( ) {}\n", 0, "function f() {}\n");
}

function expectFile(path:String):Void
	if (switch Files.metadata(path) {
		case Ok(metadata): metadata.size == 0;
		case Err(_): true;
	})
		Script.fail('FAIL: $path was not created');

function expectText(path:String, text:String):Void {
	expectFile(path);
	if (!Files.readText(path).unwrap().contains(text))
		Script.fail('FAIL: $path does not contain $text');
}
