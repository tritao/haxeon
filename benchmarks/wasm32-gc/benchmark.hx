#!/usr/bin/env haxeon
/**
 * Times the wasm32 collector: `haxeon benchmarks/wasm32-gc/benchmark.hx [SAMPLES]` (5 by default, at most 50).
 *
 * Builds tests/programs/wasm-gc-invariants.hx twice for wasm32 with memory statistics: once collecting at every allocation
 * (--wasm-gc-stress), once with the default budget. Then benchmark-gc.js beside it runs its allocation-burst,
 * deep-chain and wide-array exports under Node and prints the median time, allocations, collections and linear memory of
 * each, as JSON (the compiler's own output goes to out/wasm-gc-benchmark-compile.log).
 */
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;

function main() {
	var samples = Environment.arguments().length == 0 ? "5" : Environment.arguments()[0],
		root = checkout(),
		out = root.join("out"),
		fixture = root.join("tests/programs/wasm-gc-invariants.hx"),
		stress = out.join("wasm-gc-benchmark-stress.wasm"),
		budget = out.join("wasm-gc-benchmark-budget.wasm"),
		common = [
			"--target=wasm32",
			"--wasm-memory-stats",
			"--entry=wasm-gc-invariants",
			'--root=${root.join("tests/programs")}'
		];
	Files.createDirectory(out).unwrap();
	compile(common.concat([
		"--wasm-gc-stress",
		"--export=wasm-gc-invariants.allocationBurst",
		'--output=$stress',
		fixture
	]));
	compile(common.concat([
		"--export=wasm-gc-invariants.allocationBurst", "--export=wasm-gc-invariants.deepGraphExercise",
		"--export=wasm-gc-invariants.wideGraphExercise", '--output=$budget', fixture.toString()
	]));
	Script.check("node", [
		Path.of(Script.directory()).join("benchmark-gc.js").toString(),
		stress.toString(),
		budget.toString(),
		samples
	]);
}

/** The compiler of this checkout, built through the tool cache; its progress goes to a log, so the output is the JSON. */
function compile(arguments:Array<String>):Void
	Script.check(Script.haxeon(), ["dev", "run", "compiler.driver.CompilerMain"].concat(arguments),
		{log: checkout().join("out/wasm-gc-benchmark-compile.log").toString()});

function checkout():Path
	return Path.of(Script.directory()).join("../..");
