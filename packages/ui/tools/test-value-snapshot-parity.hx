#!/usr/bin/env haxeon
/**
 * The UI value-type fixtures on HashLink, Wasm32 and Wasm GC, with and without inlining: `haxeon
 * packages/ui/tools/test-value-snapshot-parity.hx [GROUP...]`. Each group's entry must build and return 42 everywhere, and
 * every other fixture in tests/value-types is a use of its types they must reject, an implicit raw-value conversion unless
 * the fixture says otherwise, rejected with its type error on HashLink and on Wasm. A fixture whose first line is
 * `// Rejected with: ERROR` must fail with that error; the others with the raw-value conversion's. This UI graph reaches higher-order closure adapters that the Showcase does not.
 * Programs run `TEST_JOBS` at a time (4 by default: each compile holds the whole UI).
 */
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;
import std.script.Script.ScriptJob;
import std.toml.Toml;

class Fixtures {
	public static final GROUPS = [
		"local-snapshot", "host-lifecycle", "style-kinds", "cursor-shape", "layout-codes", "layout-policies",
		"text-codes", "widget-kinds", "style-identities",
		"presentation-kinds", "native-boundary-kinds", "ui-flags", "typed-ids"
	];

	/** The error of an implicit raw-value conversion, which a rejected fixture fails with unless it names another. */
	public static final RAW_VALUE_ERROR = 'E1002: Type mismatch for local "state"';

	static inline final REJECTED_WITH = "// Rejected with: ";

	/** The error `source`, a rejected fixture, must fail with. */
	public static function expectedError(source:String):String
		return source.startsWith(REJECTED_WITH) ? source.removePrefix(REJECTED_WITH).lines()[0] : RAW_VALUE_ERROR;

	public static final MEMORY_CONTRACT =
		'{"name":"nativekit-haxeon-linear-memory","version":1,"address_model":"wasm32","page_size":65536,"host_base":0,'
		+ '"host_limit":134217728,"guest_base":134217728,"guest_limit":268435456,"memory_size":268435456}';

	/** Instantiates a Wasm module with no host but Math, and checks that main() returns 42. */
	public static final WASM_RUNNER =
		'const fs = require("fs");
(async () => {
  const [file, label] = process.argv.slice(2);
  const module = new WebAssembly.Module(fs.readFileSync(file));
  const imports = {env: {memory: new WebAssembly.Memory({initial: 4096, maximum: 4096})}};
  for (const entry of WebAssembly.Module.imports(module)) {
    if (entry.kind !== "function") continue;
    const group = imports[entry.module] ??= {};
    const mathName = entry.name.replace(/^__math_/, "");
    if (entry.module === "haxeon_runtime" && entry.name.startsWith("__math_") &&
        (mathName === "is_finite" || typeof Math[mathName] === "function")) {
      group[entry.name] = mathName === "is_finite" ? Number.isFinite : Math[mathName];
    } else {
      group[entry.name] = () => { throw new Error(`Unexpected host call: $${entry.module}.$${entry.name}`); };
    }
  }
  const instance = await WebAssembly.instantiate(module, imports);
  const result = instance.exports.main();
  if (result !== 42) throw new Error(`$${label} returned $${result}`);
})().catch(error => { console.error(error); process.exitCode = 1; });
';
}

/** The compiler's source roots of the package at `directory`: its `src`, under the root package its manifest names. */
function packageRoots(directory:String):Array<String> {
	var manifest = Toml.parse(Files.readText('$directory/haxeon.toml').unwrap()).unwrap();
	var rootPackage = manifest.string("rootPackage");
	if (rootPackage == null)
		Script.fail('$directory/haxeon.toml names no rootPackage');
	return ['--root=$directory/src', '--package-root=$rootPackage=$directory/src'];
}

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../../..")).unwrap().toString(),
		ui = '$root/packages/ui',
		fixtures = '$ui/tests/value-types',
		hl = Script.vm(),
		work = '$root/out/ui-value-parity';
	var configured = Environment.variable("HAXEON_COMPILER_HL");
	// One non-null binding: the jobs below capture it.
	final compiler:String = configured == null || configured == "" ? Script.output(Script.haxeon(), [
		"dev",
		"tool-path",
		"compiler.driver.CompilerMain"
	]) : configured;
	Files.createDirectory(work).unwrap();
	var memory = '$work/memory.json', runner = '$work/run-wasm.js';
	Files.writeText(memory, Fixtures.MEMORY_CONTRACT + "\n").unwrap();
	Files.writeText(runner, Fixtures.WASM_RUNNER).unwrap();

	var groups = Environment.arguments().length > 0 ? Environment.arguments() : Fixtures.GROUPS;
	for (group in groups) {
		if (!Fixtures.GROUPS.contains(group))
			Script.fail('Unknown UI value fixture group: $group', 2);
	}
	// Every fixture that is not a group's entry is a conversion one of the groups must reject.
	var rejected = [for (file in Script.files(fixtures, ".hx")) {
		var name = file.slice(file.startIndex(), file.findLast(".hx"));
		if (!Fixtures.GROUPS.contains(name)
			&& groups.any(group -> name.startsWith(group + "-"))) {
			name;
		}
	}];
	var nativeLibraries = [
		'$root/out',
		(Path.of(hl).parent() ?? Path.of(".")).toString(),
		'$root/out/packages/ui/native'
	];
	var inherited = Environment.variable("LD_LIBRARY_PATH");
	if (inherited != null && inherited != "")
		nativeLibraries.push(inherited);
	var env = ["LD_LIBRARY_PATH" => nativeLibraries.join(":")];

	var parallel = Script.jobs(4);
	var roots = ['--root=$fixtures'];
	for (name in ["ui", "editor", "platform-core", "platform", "canvas"])
		roots = roots.concat(packageRoots('$root/packages/$name'));
	function options(target:String, inlining:Bool):Array<String> {
		var wasm = target != "hl";
		return (inlining ? [] : ["--no-inline"]).concat(wasm ? [
			'--target=$target',
			"--wasm-import-memory",
			'--wasm-memory-contract=$memory'
		] : []).concat(roots).concat([
			'--ffi-interface=$root/packages/platform-core/bindings/nativekit.hxi',
			'--ffi-projection=$root/packages/platform-core/bindings/nativekit.hxmap',
			'--ffi-interface=$root/packages/platform-core/bindings/nativekit-net.hxi',
			'--ffi-projection=$root/packages/platform-core/bindings/nativekit-net.hxmap',
			'--ffi-interface=$root/packages/platform/bindings/nativekit-window.hxi',
			'--ffi-projection=$root/packages/platform/bindings/nativekit-window.hxmap',
			'--ffi-interface=$root/packages/canvas/bindings/nativekit-canvas.hxi',
			'--ffi-projection=$root/packages/canvas/bindings/nativekit-canvas.hxmap',
			'--ffi-interface=$ui/bindings/nativekit-ui.hxi',
			'--ffi-projection=$ui/bindings/nativekit-ui.hxmap'
		]);
	}
	function compile(target:String, inlining:Bool, entry:String, output:String, log:String):ScriptJob
		return {
			command: hl,
			arguments: [compiler].concat(options(target, inlining)).concat([
				'--entry=$entry', '--output=$output', '$fixtures/$entry.hx'
			]),
			options: {env: env, log: log}
		};

	// Each group's entry builds and returns 42 on every target, with and without inlining.
	var builds:Array<{entry:String, label:String, target:String, inlining:Bool, artifact:String, log:String}> = [];
	for (inlining in [false, true]) {
		for (target in ["hl", "wasm32", "wasm-gc"]) {
			for (entry in groups) {
				var name = '$entry-${inlining ? 1 : 0}-$target';
				builds.push({
					entry: entry,
					label: '$target, inline=${inlining ? 1 : 0}',
					target: target,
					inlining: inlining,
					artifact: '$work/$name.${target == "hl" ? "hl" : "wasm"}',
					log: '$work/$name.log'
				});
			}
		}
	}
	var built = Script.runAll([
		for (build in builds)
			compile(build.target, build.inlining, build.entry, build.artifact, build.log)
	], parallel);
	for (index in 0...builds.length) {
		if (built[index] != 0)
			Script.fail('FAIL: ${builds[index].entry} does not build on ${builds[index].label}:\n${Files.readText(builds[index].log).unwrap()}');
	}
	var ran = Script.runAll([
		for (build in builds)
			build.target == "hl" ? {
				command: hl,
				arguments: [build.artifact],
				options: {env: env, log: build.log + ".run"}
			} : {
				command: "node",
				arguments: [runner, build.artifact, build.label],
				options: {env: env, log: build.log + ".run"}
			}
	], parallel);
	for (index in 0...builds.length) {
		var build = builds[index];
		if (ran[index] != (build.target == "hl" ? 42 : 0))
			Script.fail('FAIL: ${build.entry} on ${build.label} exited with ${ran[index]}:\n${Files.readText(build.log + ".run").unwrap()}');
		println('PASS: ${build.entry} on ${build.label}');
	}

	// Every other fixture is a conversion the typer rejects, which no backend or inlining setting reaches: it is checked once
	// on HashLink and once on Wasm, whose standard library differs.
	var checks:Array<{entry:String, target:String, log:String}> = [
		for (target in ["hl", "wasm32"])
			for (entry in rejected)
			{entry: entry, target: target, log: '$work/rejected-$entry-$target.log'}
	];
	var rejections = Script.runAll([
		for (check in checks)
			compile(check.target, true, check.entry,
			'$work/rejected-${check.entry}.${check.target == "hl" ? "hl" : "wasm"}', check.log)
	], parallel);
	for (index in 0...checks.length) {
		var check = checks[index];
		if (rejections[index] == 0)
			Script.fail('FAIL: ${check.entry} compiled on ${check.target}; it must be rejected');
		var expected = Fixtures.expectedError(Files.readText('$fixtures/${check.entry}.hx').unwrap());
		// The status alone would pass a compiler that failed for any other reason, so the rejection must be this one.
		if (!Files.readText(check.log).unwrap().contains(expected))
			Script.fail('FAIL: ${check.entry} was rejected on ${check.target} without "$expected":\n${Files.readText(check.log).unwrap()}');
		println('PASS: ${check.entry} is rejected with "$expected" on ${check.target}');
	}
}
