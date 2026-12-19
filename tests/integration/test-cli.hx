#!/usr/bin/env haxeon
/**
 * The project CLI as a user meets it, on every platform: `create` of a console project (with a package name), `doctor`,
 * `platforms`, a host build, a wasm32 build (a module with Wasm's magic), `run` (the program's own status), and an Android
 * project, in a directory whose path has spaces, whose generated Gradle inputs and assets are prepared without an Android
 * toolchain. It is the haxeon-cli suite, and on Windows a CI step of its own (scripts/haxeon.ps1).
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
			"test-haxeon-cli"
		]);
	if (FileSystem.exists(work))
		Script.check("cmake", ["-E", "rm", "-rf", work]);
	// Runs a command in `directory`, its output in the test's own directory, and stops the test when it fails.
	function haxeon(arguments:Array<String>, directory:String, name:String):Void
		Script.check(Script.haxeon(), arguments, {cwd: directory, log: Path.join([work, name + ".log"])});
	var project = Path.join([work, "console"]);
	FileSystem.createDirectory(project);

	haxeon(["create", ".", "--template", "console"], project, "create");
	if (!~/^\[package\]\s*\r?\nname\s*=\s*"[^"]+"/m.match(File.getContent(Path.join([project, "haxeon.toml"]))))
		Script.fail("FAIL: haxeon create did not write a non-empty package name");
	File.saveContent(Path.join([project, "src", "Main.hx"]),
		"function main():Int return Sys.args().length == 1 ? 42 : 43;\n");
	haxeon(["doctor"], project, "doctor");
	haxeon(["platforms"], project, "platforms");
	haxeon(["build"], project, "build");
	expectFile(Path.join([project, "build", "host", "main.hl"]));
	haxeon(["build", "--target", "wasm32"], project, "build-wasm32");
	var wasm = Path.join([project, "build", "wasm32", "main.wasm"]);
	expectFile(wasm);
	if (File.getBytes(wasm).sub(0, 4).toHex() != "0061736d")
		Script.fail('FAIL: $wasm does not start with the Wasm magic');

	var android = Path.join([work, "with spaces", "android-project"]);
	FileSystem.createDirectory(android);
	haxeon(["create", ".", "--platforms", "android"], android, "create-android");
	var generated = Path.join([android, "build", "generated", "android"]);
	haxeon([
		"build", "--target", "android", "--project", android, "--gradle-inputs", Path.join([
			generated,
			"inputs.properties"
		])
	], work, "build-android");
	for (artifact in ["app.hl", "app.hli", "app.hcs"])
		expectFile(Path.join([generated, "assets", artifact]));
	expectText(Path.join([generated, "inputs.properties"]), "id=com.example.android_project");
	expectText(Path.join([generated, "haxeon.cmake"]), "HAXEON_APP_ID");
	if (Script.output(Script.haxeon(), ["build", "--target", "android", "--project", android, "--plan"], {cwd: work})
		.indexOf("app.hl.hcs") < 0)
		Script.fail("FAIL: the Android build plan does not name app.hl.hcs");
	var gradle = ~/^gradle=(.*)$/m;
	if (!gradle.match(File.getContent(Path.join([root, "native", "android", "versions.txt"]))))
		Script.fail("FAIL: native/android/versions.txt names no gradle version");
	expectText(Path.join([android, "android", "gradle", "wrapper", "gradle-wrapper.properties"]),
		'/gradle-${StringTools.trim(gradle.matched(1))}-bin.zip');

	var log = Path.join([work, "run.log"]),
		status = Script.run(Script.haxeon(), [
			"run",
			"--project",
			project,
			"--",
			"hello"
		],
			{cwd: work, log: log});
	if (status != 42)
		Script.fail('FAIL: haxeon run returned $status, expected 42; its log:\n${File.getContent(log)}');
	Sys.println("PASS: project CLI create, doctor, target listing, host run, wasm32 build, and Android asset generation");
}

function expectFile(path:String):Void
	if (!FileSystem.exists(path) || FileSystem.stat(path).size == 0)
		Script.fail('FAIL: $path was not created');

function expectText(path:String, text:String):Void {
	expectFile(path);
	if (File.getContent(path).indexOf(text) < 0)
		Script.fail('FAIL: $path does not contain $text');
}
