#!/usr/bin/env haxeon
/**
 * A web app with a native package the SDK's prebuilt web host lacks (docs/design/PROJECT_BUILDS.md, Web runner): its web runner
 * builds the app's native host with Emscripten, from the generated fragment, and stages it beside the program. Both Wasm targets
 * build; the bundle has the host, exporting the C function the program imports; and under Node the program, instantiated on the
 * host's memory through haxeon-host.js, calls that function. Without Emscripten the build fails, saying it needs Emscripten.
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
			"test-web-native-packages"
		]);
	if (FileSystem.exists(work))
		Script.check("cmake", ["-E", "rm", "-rf", work]);
	FileSystem.createDirectory(work);

	var schedulerLog = Path.join([work, "wake-scheduler.log"]);
	expectStatus(Script.run("node", [Path.join([root, "tests", "integration", "web-wake-scheduler.cjs"])],
		{log: schedulerLog}), 0, schedulerLog, "browser wake scheduling");

	var log = Path.join([work, "create.log"]);
	expectStatus(haxeon(["create", "counter-app", "--platforms", "web"], work, log), 0, log, "create a web app");
	var app = Path.join([work, "counter-app"]);
	if (!FileSystem.exists(Path.join([app, "web", "CMakeLists.txt"])))
		Script.fail("FAIL: the web runner has no CMakeLists.txt for its native host");

	// A package with a C library of its own, which the prebuilt host does not have, and a program that calls it.
	write(app, "counter/haxeon.toml", [
		"version = 1",
		'sourceRoots = ["src"]',
		"",
		"[package]",
		'name = "counter"',
		"",
		"[native.cmake]",
		'source = "native"',
		'target = "counter_native"',
		'library = "counter_native"',
		"",
		"[ffi]",
		'interfaces = ["bindings/counter.hxi"]',
		'projections = ["bindings/counter.hxmap"]',
		""
	].join("\n"));
	write(app, "counter/bindings/counter.hxi", [
		'interface CounterNative @target("portable") @library("counter_native") {',
		"\textern fn counter_step(value: i32) -> i32;",
		"}",
		""
	].join("\n"));
	write(app, "counter/bindings/counter.hxmap", '{\n  "interface": "CounterNative",\n  "package": "counter.ffi"\n}\n');
	write(app, "counter/native/CMakeLists.txt", [
		"cmake_minimum_required(VERSION 3.21)",
		"project(counter_native LANGUAGES C)",
		"add_library(counter_native STATIC counter.c)",
		""
	].join("\n"));
	write(app, "counter/src/counter/Counter.hx", [
		"package counter;",
		"",
		"/** One more than `value`, from the package's C library. */",
		"function step(value:Int):Int",
		"\treturn counter.ffi.CounterNative.counter_step(value);",
		""
	].join("\n"));
	write(app, "counter/native/counter.c", "int counter_step(int value) { return value + 1; }\n");
	var manifest = File.getContent(Path.join([app, "haxeon.toml"]));
	write(app, "haxeon.toml",
		StringTools.replace(manifest, "[dependencies]\n", '[dependencies]\ncounter = { path = "counter" }\n'));
	var main = File.getContent(Path.join([app, "src", "Main.hx"]));
	write(app, "src/Main.hx", main + [
		"",
		"/** The counter package's C function, called by the test through the page's exports. */",
		"function counterStep(value:Int):Int",
		"\treturn counter.Counter.step(value);",
		""
	].join("\n"));
	File.saveContent(Path.join([app, "web", "exports.txt"]), File.getContent(Path.join([app, "web", "exports.txt"]))
		+ "Main.counterStep\n");

	var emscripten = Path.join([root, "vendor", "nativekit", ".tools", "emsdk", "upstream", "emscripten", "emcmake"]);
	if (!FileSystem.exists(emscripten) && Sys.getEnv("EMSDK") == null) {
		log = Path.join([work, "no-emscripten.log"]);
		expectStatus(haxeon(["build", "--target", "wasm32"], app, log), 2, log, "building without Emscripten");
		expectText(log, "needs Emscripten", "building without Emscripten");
		Sys.println("PASS: a web app with its own native package needs Emscripten, and says so (Emscripten is not installed here)");
		return;
	}

	for (target in ["wasm32", "wasm-gc"]) {
		log = Path.join([work, target + ".log"]);
		expectStatus(haxeon(["build", "--target", target], app, log), 0, log, 'building the $target web bundle');
		var bundle = Path.join([app, "build", "web", target]);
		for (file in [
			"index.html",
			"haxeon-host.js",
			"haxeon-build.js",
			"main.wasm",
			"host/host.js",
			"host/host.wasm",
			"host/haxeon_memory_contract.json"
		])
			if (!FileSystem.exists(Path.join([bundle, file])))
				Script.fail('FAIL: the $target web bundle lacks $file');
		if (FileSystem.exists(Path.join([bundle, "CMakeLists.txt"])))
			Script.fail('FAIL: the $target web bundle has the host\'s CMake project');
		var exports = File.getContent(Path.join([app, "build", "generated", "web", "host-exports.json"]));
		if (exports.indexOf('"_counter_step"') < 0)
			Script.fail('FAIL: the host does not export the program\'s import counter_step: $exports');
		log = Path.join([work, target + "-node.log"]);
		expectStatus(Script.run("node", [Path.join([root, "tests", "integration", "web-native-host.cjs"]), bundle],
			{log: log}), 0, log,
			'running the $target program on its native host');
		expectText(log, "counterStep(41) = 42", 'the $target program\'s call into its native package');
	}
	Sys.println("PASS: a web app builds its native packages into its own host with Emscripten, for wasm32 and wasm-gc, and its "
		+ "program calls them through haxeon-host.js");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${File.getContent(log)}');

function expectText(log:String, text:String, what:String):Void
	if (File.getContent(log).indexOf(text) < 0)
		Script.fail('FAIL: $what lacks "$text"; the log:\n${File.getContent(log)}');

function write(directory:String, path:String, content:String):Void {
	var file = Path.join([directory, path]);
	FileSystem.createDirectory(Path.directory(file));
	File.saveContent(file, content);
}
