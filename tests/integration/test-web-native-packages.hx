#!/usr/bin/env haxeon
/**
 * A web app with a native package the SDK's prebuilt web host lacks (docs/design/PROJECT_BUILDS.md, Web runner): its web runner
 * builds the app's native host with Emscripten, from the generated fragment, and stages it beside the program. Both Wasm targets
 * build; the bundle has the host, exporting the C function the program imports; and under Node the program, instantiated on the
 * host's memory through haxeon-host.js, calls that function. Without Emscripten the build fails, saying it needs Emscripten.
 */
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-web-native-packages';
	Files.removeTree(work).unwrap();
	Files.createDirectory(work).unwrap();

	var schedulerLog = '$work/wake-scheduler.log';
	expectStatus(Script.run("node", ['$root/tests/integration/web-wake-scheduler.cjs'],
		{log: schedulerLog}), 0, schedulerLog, "browser wake scheduling");

	var log = '$work/create.log';
	expectStatus(haxeon(["create", "counter-app", "--platforms", "web"], work, log), 0, log, "create a web app");
	var app = '$work/counter-app';
	// The test adds an export to the web runner, so it ejects the runner the SDK would otherwise manage.
	log = '$work/eject.log';
	expectStatus(haxeon(["create", ".", "--eject", "web"], app, log), 0, log, "eject the web runner");
	if (!exists('$app/web/CMakeLists.txt'))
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
	var manifest = Files.readText('$app/haxeon.toml').unwrap();
	write(app, "haxeon.toml",
		manifest.replace("[dependencies]\n", '[dependencies]\ncounter = { path = "counter" }\n'));
	var main = Files.readText('$app/src/Main.hx').unwrap();
	write(app, "src/Main.hx", main + [
		"",
		"/** The counter package's C function, called by the test through the page's exports. */",
		"function counterStep(value:Int):Int",
		"\treturn counter.Counter.step(value);",
		""
	].join("\n"));
	Files.writeText('$app/web/exports.txt', Files.readText('$app/web/exports.txt').unwrap()
		+ "Main.counterStep\n").unwrap();

	var emscripten = '$root/vendor/nativekit/.tools/emsdk/upstream/emscripten/emcmake';
	if (!exists(emscripten) && Environment.variable("EMSDK") == null) {
		log = '$work/no-emscripten.log';
		expectStatus(haxeon(["build", "--target", "wasm32"], app, log), 2, log, "building without Emscripten");
		expectText(log, "needs Emscripten", "building without Emscripten");
		println("PASS: a web app with its own native package needs Emscripten, and says so (Emscripten is not installed here)");
		return;
	}

	for (target in ["wasm32", "wasm-gc"]) {
		log = '$work/$target.log';
		expectStatus(haxeon(["build", "--target", target], app, log), 0, log, 'building the $target web bundle');
		var bundle = '$app/build/web/$target';
		for (file in [
			"index.html",
			"haxeon-host.js",
			"haxeon-build.js",
			"main.wasm",
			"host/host.js",
			"host/host.wasm",
			"host/haxeon_memory_contract.json"
		])
			if (!exists('$bundle/$file'))
				Script.fail('FAIL: the $target web bundle lacks $file');
		if (exists('$bundle/CMakeLists.txt'))
			Script.fail('FAIL: the $target web bundle has the host\'s CMake project');
		var exports = Files.readText('$app/build/generated/web/host-exports.json').unwrap();
		if (exports.indexOf('"_counter_step"') < 0)
			Script.fail('FAIL: the host does not export the program\'s import counter_step: $exports');
		log = '$work/$target-node.log';
		expectStatus(Script.run("node", ['$root/tests/integration/web-native-host.cjs', bundle],
			{log: log}), 0, log,
			'running the $target program on its native host');
		expectText(log, "counterStep(41) = 42", 'the $target program\'s call into its native package');
	}
	println("PASS: a web app builds its native packages into its own host with Emscripten, for wasm32 and wasm-gc, and its "
		+ "program calls them through haxeon-host.js");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${Files.readText(log).unwrap()}');

function expectText(log:String, text:String, what:String):Void
	if (Files.readText(log).unwrap().indexOf(text) < 0)
		Script.fail('FAIL: $what lacks "$text"; the log:\n${Files.readText(log).unwrap()}');

function write(directory:String, path:String, content:String):Void {
	var file = Path.of(directory).join(path);
	Files.createDirectory(file.parent() ?? Path.of(".")).unwrap();
	Files.writeText(file, content).unwrap();
}

/** Whether something is at `path`. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();
