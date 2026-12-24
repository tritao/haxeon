#!/usr/bin/env haxeon
/**
 * Checks that the compiler in this tree can build itself, to a fixed point:
 * `haxeon scripts/check-self-hosting.hx`.
 *
 * The seed is the compiler built from these sources via `bootstrap/compiler.hl` (`haxeon dev tool-path`); stage 1 is built by the seed, stage 2
 * by stage 1 and stage 3 by stage 2. Stages 2 and 3 must be identical; stage 1 need not be if the checked-in seed was built from
 * earlier sources. Unlike `haxeon dev bootstrap --self` this does not stop at one pass, so it also catches a change that the
 * sources can no longer reach a fixed point from.
 */
import std.fs.Files;
import std.fs.Path;
import std.io.Stdio;
import std.process.Environment;
import std.script.Script;

function main() {
	// Every entry point that ships or that the tools run is built by the self-hosted compiler, so a construct Haxeon does not
	// compile cannot slip into one unnoticed. An entry with a known gap is listed with why it does not build yet; the check
	// fails once it builds, so the list is cut as gaps close.
	var buildingEntries = [
		"compiler.driver.CompilerMain", "compiler.driver.SimpleMain", "compiler.ffi.ImportMain",
		"compiler.ffi.AuditMain",
		"compiler.ffi.CheckMain", "compiler.ffi.ProjectMain", "editor.EditorServiceMain",
		"cli.CompilerServer", "cli.dev.BuildMain", "cli.Cli", "editor.lsp.LspMain", "cli.lint.LintMain"
	];
	var entryGaps:Map<String, String> = [];
	var root = Files.canonical(Path.of(Script.directory()).join("..")).unwrap().toString(),
		hl = Script.vm(),
		work = '$root/out/self-hosting',
		haxeBuiltCompiler = Script.output(Script.haxeon(), ["dev", "tool-path", "compiler.driver.CompilerMain"]);
	Files.createDirectory(work).unwrap();

	var sources = '$work/compiler-sources.txt';
	Files.writeText(sources, sourceList(root, ["src", "stdlib"])).unwrap();
	// Tool artifacts, the compiler and every entry point below, build in the mode the build gives the checked-in bootstrap
	// (cli.dev.ToolArtifacts.BUILD_MODE), so the fixed point exercises the code generation the bootstrap is built with. The
	// program cases further down still build in development mode, which covers its metadata.
	var toolMode = "--build-mode=" + Script.output(Script.haxeon(), ["dev", "tool-build-mode"]).trim();
	var arguments = [
		toolMode, "--compat=haxe", "--entry=compiler.driver.CompilerMain", "--root=src", "--root=stdlib",
		"--root=stdlib/compat", '--sources-file=$sources'
	];

	var previous = haxeBuiltCompiler;
	for (stage in 1...4) {
		println('stage $stage: building the compiler with ${Path.of(previous).name()}');
		step(hl, [previous, '--output=$work/stage-$stage.hl'].concat(arguments), root, '$work/stage-$stage.log',
			'${Path.of(previous).name()} could not build the compiler sources');
		previous = '$work/stage-$stage.hl';
	}
	for (suffix in ["", ".functions"])
		if (!Script.sameContent('$work/stage-2.hl$suffix', '$work/stage-3.hl$suffix'))
			Script.fail('FAIL: stage 2 and stage 3 differ ($work/stage-2.hl$suffix, $work/stage-3.hl$suffix)');
	println("PASS: the compiler builds itself to a fixed point");

	var entrySources = '$work/entry-sources.txt';
	Files.writeText(entrySources, sourceList(root, ["src", "stdlib", "lib/portable"])).unwrap();
	var gapEntries = [for (entry in entryGaps.keys()) entry], entries = buildingEntries.concat(gapEntries);
	var statuses = Script.runAll([
		for (entry in entries)
			{
				command: hl,
				arguments: [
					'$work/stage-1.hl', toolMode, "--compat=haxe", '--entry=$entry', "--root=src", "--root=stdlib",
					"--root=stdlib/compat", "--root=lib/portable",
					"--package-root=std.document=packages/document/src", "--escaping-closures=packages/document/src",
					"--package-root=std.expression=packages/expression/src",
					"--escaping-closures=packages/expression/src",
					"--package-root=std.schema=packages/schema/src", "--escaping-closures=packages/schema/src",
					'--sources-file=$entrySources', '--output=$work/entry-$entry.hl'
				],
				options: {cwd: root, log: '$work/entry-$entry.log'}
			}
	], Script.jobs(processorCount()));
	for (index => entry in buildingEntries)
		if (statuses[index] != 0) {
			_ = Stdio.stderr().writeText(Script.tail('$work/entry-$entry.log', 5) + "\n");
			Script.fail('FAIL: the self-hosted compiler does not build $entry');
		}
	for (index => entry in gapEntries)
		if (statuses[buildingEntries.length + index] == 0)
			Script.fail('FAIL: $entry now builds with the self-hosted compiler (${entryGaps[entry]}); move it to buildingEntries');
	println('PASS: the self-hosted compiler builds ${buildingEntries.length} entry points; ${gapEntries.length} have known gaps');

	// A fixed point says the stages agree, not that they are right: a miscompilation the self-hosted compiler repeats when it
	// builds itself passes every check above. The program cases state their expected results, so compiling them all with the
	// self-hosted compile server catches one wherever a case exercises it. They are also rebuilt warm after edits, with the
	// reuse checks (`--check-reuse`): a resident server's second build runs code a fresh build never reaches.
	println("programs: compiling the program cases with the self-hosted compile server");
	var programsLog = '$work/programs.log';
	if (Script.run(Script.haxeon(), [
		"dev",
		"test-driver",
		'${processorCount()}',
		"--suite",
		"programs",
		"--check-reuse"
	],
		{
			cwd: root,
			env: ["HAXEON_COMPILER_SERVER_HL" => '$work/entry-cli.CompilerServer.hl'],
			log: programsLog
		}) != 0) {
		// With the line before each, which says why a compile failed.
		var lines = Files.readText(programsLog).unwrap().split("\n"), failures:Array<String> = [];
		for (index => line in lines)
			if (line.startsWith("FAIL")) {
				if (index > 0)
					failures.push(lines[index - 1]);
				failures.push(line);
			}
		_ = Stdio.stderr().writeText(failures.slice(0, 40).join("\n") + "\n" + Script.tail(programsLog, 3) + "\n");
		Script.fail("FAIL: the program cases do not all pass when the self-hosted compile server compiles them");
	}
	var summary = Script.tail(programsLog, 1);
	println('PASS: the self-hosted compile server passes the program cases (${summary.replace("Test driver: ", "")})');

	// The same equality semantics through the seed compiler and the self-hosted stage-1 compiler.
	var fixture = '$root/tests/programs/equality-self-hosting-guard.hx';
	for (compiler in [haxeBuiltCompiler, '$work/stage-1.hl'])
		for (inlining in ["0", "1"])
			for (target in ["hl", "wasm32", "wasm-gc"]) {
				var output = '$work/equality-${Path.of(compiler).name()}-$target-$inlining.bin',
					which = '($compiler, $target, inline=$inlining)';
				step(hl, [
					compiler, '--target=$target', "--entry=equality-self-hosting-guard", "--root=tests/programs",
					'--output=$output', fixture
				].concat(inlining == "0" ? ["--no-inline"] : []), root, '$work/equality-guard.log',
					'equality guard did not compile $which');
				if (target == "hl") {
					var status = Script.run(hl, [output]);
					if (status != 42)
						Script.fail('FAIL: equality guard returned $status $which');
				} else if (Script.run("node", ['$root/tests/runtime/run-equality-guard.js', output])
					!= 0)
					Script.fail('FAIL: equality guard $which');
			}
	println("PASS: Haxe-built and self-hosted compilers agree on equality across all targets");
	// Exercise the scalar closure planner with the self-hosted compiler.
	var closureFixture = '$root/tests/programs/scalar-closure-boundaries.hx',
		closureOutput = '$work/scalar-closure-boundaries.wasm';
	step(hl, [
		'$work/stage-1.hl',
		"--target=wasm-gc",
		"--entry=scalar-closure-boundaries",
		"--root=tests/programs",
		'--output=$closureOutput',
		closureFixture
	], root,
		'$work/scalar-closure-boundaries.log',
		"self-hosted compiler could not build the scalar closure boundary fixture");
	var closureCheck =
		'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;const n=e.main();if(n!==42)throw Error("scalar closure boundary returned "+n)';
	if (Script.run("node", ["-e", closureCheck, closureOutput]) != 0)
		Script.fail("FAIL: scalar closure boundary fixture failed under the self-hosted compiler");
	println("PASS: self-hosted compiler preserves the Wasm scalar closure boundary");
	if (Script.run("bash", ['$root/tests/integration/test-compiler-embedding.sh'], {cwd: root}) != 0)
		Script.fail("FAIL: the embedded compiler check failed");
}

/** Runs one build step with its output in `log`; on failure shows the log's end and stops with `failure`. */
function step(command:String, arguments:Array<String>, cwd:String, log:String, failure:String,
		?env:Map<String, String>):Void {
	if (Script.run(command, arguments, {cwd: cwd, log: log, env: env}) != 0) {
		_ = Stdio.stderr().writeText(Script.tail(log, 20) + "\n");
		Script.fail('FAIL: $failure');
	}
}

/** The `.hx` files under `directories` of `root`, one path per line relative to it, in byte order (as `LC_ALL=C sort`). */
function sourceList(root:String, directories:Array<String>):String {
	var paths = [
		for (directory in directories)
			for (file in Script.files('$root/$directory', ".hx")) '$directory/$file'
	];
	paths.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
	return paths.join("\n") + "\n";
}

/** The processors to run the driver's jobs on: NUMBER_OF_PROCESSORS on Windows, `getconf` elsewhere, else 4. */
function processorCount():Int {
	var count = Environment.operatingSystem() == Windows
		? Int.parse(Environment.variable("NUMBER_OF_PROCESSORS") ?? "").unwrapOr(0)
		: 0;
	if (count < 1) {
		var log = Path.of(Script.directory()).join("../out/self-hosting/processors.txt").toString();
		if (Script.run("getconf", ["_NPROCESSORS_ONLN"], {log: log}) == 0)
			count = Int.parse(Files.readText(log).unwrap().trim()).unwrapOr(0);
	}
	return count < 1 ? 4 : count;
}
