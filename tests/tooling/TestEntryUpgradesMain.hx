import build.HashLinkPath;
import cli.TestEntry;
import compiler.core.Paths;
import compiler.core.UsageError;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import platform.HostFiles;
import platform.ProcessStatus;
import platform.Target;
import project.ProjectDiscovery;
import project.Sdk;
import runtime.SystemRandom;
import std.Exception;
import std.fs.Files;
import std.process.Environment;

/**
 * Verifies `@:test` runner upgrades: `Result<Void, E>` return types with postfix `?`,
 * `@:test("custom display name")`, `@:test(skip = "reason")` / `@:test(skip)`,
 * and `@:test(timeout = ms)`, both at `TestEntry.write` generation time and end-to-end execution.
 */
class TestEntryUpgradesMain {
	static function main():Void {
		var temp = Environment.variable("TMPDIR") ?? "/tmp",
			work = Paths.join([temp, 'haxeon-test-entry-upgrades-${SystemRandom.next(0x3fffffff)}']);
		HostFiles.createDirectory(work);
		try {
			verifyGenerationAndExecution(work);
			verifyInvalidMetadataRejected(work);
		} catch (error:Exception) {
			remove(work);
			throw error;
		}
		remove(work);
		println("PASS: @:test runner supports Result<Void, E>, custom names, skip, and per-test timeout");
	}

	static function verifyGenerationAndExecution(work:String):Void {
		var projectDir = Paths.join([work, "proj"]),
			srcDir = Paths.join([projectDir, "src"]),
			entryDir = Paths.join([projectDir, "build", "test-entry"]),
			manifestPath = Paths.join([projectDir, "haxeon.toml"]),
			suitePath = Paths.join([srcDir, "Suite.hx"]),
			outputHl = Paths.join([projectDir, "build", "tests.hl"]);
		HostFiles.createDirectory(srcDir);
		HostFiles.writeText(manifestPath,
			'[package]\nname = "test-entry-upgrades"\nversion = "0.1.0"\n\n[build]\nsourceRoots = ["src"]\n');
		HostFiles.writeText(suitePath, [
			'import std.test.Expect;',
			'',
			'var skippedRan = false;',
			'',
			'function parsePositive(text:String):Result<Int, String> {',
			'\tvar value = switch Int.parse(text) {',
			'\t\tcase Ok(n): n;',
			'\t\tcase Err(_): return Err("not an int");',
			'\t};',
			'\treturn value > 0 ? Ok(value) : Err("not positive");',
			'}',
			'',
			'@:test function plain():Void',
			'\tExpect.equal(1 + 1, 2);',
			'',
			'@:test function withResultOk():Result<Void, String> {',
			'\tvar n = parsePositive("42")?;',
			'\tExpect.equal(n, 42);',
			'\treturn Ok();',
			'}',
			'',
			'@:test function withResultErr():Result<Void, String>',
			'\treturn Err("boom");',
			'',
			'@:test("custom display name") function renamed():Void',
			'\tExpect.that(true);',
			'',
			'@:test(skip = "not ready") function skipped():Void {',
			'\tskippedRan = true;',
			'\tExpect.fail("skipped test must not run");',
			'}',
			'',
			'@:test(skip) function skippedBare():Void {',
			'\tskippedRan = true;',
			'\tExpect.fail("bare skipped test must not run");',
			'}',
			'',
			'@:test("named skip", skip = "wip") function skippedNamed():Void {',
			'\tskippedRan = true;',
			'\tExpect.fail("named skipped test must not run");',
			'}',
			'',
			'@:test(timeout = 2000) function customTimeout():Void',
			'\tExpect.equal(skippedRan, false);',
			''
		].join("\n"));

		var target = Target.detectHost(),
			resolved = ProjectDiscovery.resolve(manifestPath, target, false),
			writtenRoot = TestEntry.write(resolved, entryDir, [], target, ""),
			entryPath = Paths.join([writtenRoot, TestEntry.MODULE + ".hx"]),
			generated = HostFiles.readText(entryPath);

		expect(generated.contains("import std.test.Expect;"),
			'Expected Expect import in generated entry:\n$generated');
		expect(generated.contains('new TestCase("Suite.plain", Suite.plain)'),
			'Missing plain TestCase:\n$generated');
		expect(generated.contains('new TestCase("Suite.withResultOk", () -> switch Suite.withResultOk()'),
			'Missing withResultOk wrapper:\n$generated');
		expect(generated.contains('new TestCase("Suite.withResultErr", () -> switch Suite.withResultErr()'),
			'Missing withResultErr wrapper:\n$generated');
		expect(generated.contains('new TestCase("custom display name", Suite.renamed)'),
			'Missing renamed TestCase:\n$generated');
		expect(generated.contains('new TestCase("Suite.skipped", Suite.skipped, "not ready")'),
			'Missing skipped TestCase:\n$generated');
		expect(generated.contains('new TestCase("Suite.skippedBare", Suite.skippedBare, "")'),
			'Missing skippedBare TestCase:\n$generated');
		expect(generated.contains('new TestCase("named skip", Suite.skippedNamed, "wip")'),
			'Missing skippedNamed TestCase:\n$generated');
		expect(generated.contains('new TestCase("Suite.customTimeout", Suite.customTimeout, null, 2000)'),
			'Missing customTimeout TestCase:\n$generated');

		var compileArgs = [
			"--target=hl",
			"--entry=" + TestEntry.MODULE,
			"--root=" + writtenRoot,
			"--root=" + srcDir,
			"--output=" + outputHl,
			entryPath,
			suitePath
		];
		CompilerDriver.compile(CompilerArguments.parse(compileArgs), _ -> {});
		expect(HostFiles.exists(outputHl), 'Compiled test bytecode was not written to $outputHl');

		var sdk = Sdk.current() ?? Sdk.ofCheckout(Files.workingDirectory().toString()),
			hl = HashLinkPath.executable(sdk);

		var all = runProcess(hl, [outputHl]);
		expect(all.code == 1, 'Expected full run to exit 1 (withResultErr fails), got ${all.code}:\n${all.output}');
		expect(all.output.contains("FAIL Suite.withResultErr"), 'Missing FAIL Suite.withResultErr:\n${all.output}');
		expect(all.output.contains("test returned Err(boom)"), 'Missing Err(boom) message:\n${all.output}');
		expect(all.output.contains("SKIP Suite.skipped: not ready"), 'Missing SKIP Suite.skipped:\n${all.output}');
		expect(all.output.contains("SKIP Suite.skippedBare\n"), 'Missing SKIP Suite.skippedBare:\n${all.output}');
		expect(all.output.contains("SKIP named skip: wip"), 'Missing SKIP named skip:\n${all.output}');
		expect(all.output.contains("4 passed, 1 failed, 3 skipped"), 'Unexpected summary:\n${all.output}');

		var okOnly = runProcess(hl, [outputHl, "--filter", "withResultOk"]);
		expect(okOnly.code == 0 && okOnly.output.contains("1 passed, 0 failed"),
			'Expected withResultOk to pass:\n${okOnly.output}');

		var renamedOnly = runProcess(hl, [outputHl, "--filter", "custom display name"]);
		expect(renamedOnly.code == 0 && renamedOnly.output.contains("1 passed, 0 failed"),
			'Expected custom display name filter to pass:\n${renamedOnly.output}');

		var skippedOnly = runProcess(hl, [outputHl, "--filter", "skip"]);
		expect(skippedOnly.code == 0 && skippedOnly.output.contains("0 passed, 0 failed, 3 skipped"),
			'Expected skipped tests not to run or fail:\n${skippedOnly.output}');

		var timeoutOnly = runProcess(hl, [outputHl, "--filter", "customTimeout"]);
		expect(timeoutOnly.code == 0 && timeoutOnly.output.contains("1 passed, 0 failed"),
			'Expected customTimeout to pass:\n${timeoutOnly.output}');
	}

	static function verifyInvalidMetadataRejected(work:String):Void {
		var badDir = Paths.join([work, "bad"]);
		HostFiles.createDirectory(badDir);
		var cases = [
			{name: "BadTimeoutZero.hx", code: '@:test(timeout = 0) function t():Void {}'},
			{name: "BadOption.hx", code: '@:test(unknown = 1) function t():Void {}'},
			{name: "BadReturn.hx", code: '@:test function t():Int return 1;'},
			{name: "BadResultValue.hx", code: '@:test function t():Result<Int, String> return Ok(1);'}
		];
		for (item in cases) {
			var path = Paths.join([badDir, item.name]);
			HostFiles.writeText(path, item.code + "\n");
			var rejected = false;
			try TestEntry.discover([path], ["hl"]) catch (_:UsageError) rejected = true;
			expect(rejected, 'Expected UsageError for ${item.name}');
		}
	}

	static function runProcess(program:String, args:Array<String>):{code:Int, output:String} {
		var process = ProcessStatus.start(program, args),
			stdout = ProcessStatus.readAll(ProcessStatus.output(process)).toString(),
			stderr = ProcessStatus.readAll(ProcessStatus.errors(process)).toString(),
			code = ProcessStatus.wait(process) ?? -1;
		process.close();
		return {code: code, output: (stdout + stderr).split("\r\n").join("\n")};
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new Exception(message);

	static function remove(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				remove(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else
			HostFiles.deleteFile(path);
	}
}
