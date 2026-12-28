import build.HashLinkPath;
import cli.TestEntry;
import compiler.core.UsageError;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import haxe.Exception;
import haxe.io.Path;
import platform.Target;
import project.ProjectDiscovery;
import project.Sdk;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/**
 * Verifies `@:test` runner upgrades: `Result<Void, E>` return types with postfix `?`,
 * `@:test("custom display name")`, `@:test(skip = "reason")` / `@:test(skip)`,
 * and `@:test(timeout = ms)`, both at `TestEntry.write` generation time and end-to-end execution.
 */
class TestEntryUpgradesMain {
	static function main():Void {
		var temp = Sys.getEnv("TMPDIR") ?? "/tmp",
			work = Path.join([temp, 'haxeon-test-entry-upgrades-${Std.random(0x3fffffff)}']);
		FileSystem.createDirectory(work);
		try {
			verifyGenerationAndExecution(work);
			verifyInvalidMetadataRejected(work);
		} catch (error:Exception) {
			remove(work);
			throw error;
		}
		remove(work);
		Sys.println("PASS: @:test runner supports Result<Void, E>, custom names, skip, and per-test timeout");
	}

	static function verifyGenerationAndExecution(work:String):Void {
		var projectDir = Path.join([work, "proj"]),
			srcDir = Path.join([projectDir, "src"]),
			entryDir = Path.join([projectDir, "build", "test-entry"]),
			manifestPath = Path.join([projectDir, "haxeon.toml"]),
			suitePath = Path.join([srcDir, "Suite.hx"]),
			outputHl = Path.join([projectDir, "build", "tests.hl"]);
		FileSystem.createDirectory(srcDir);
		File.saveContent(manifestPath,
			'[package]\nname = "test-entry-upgrades"\nversion = "0.1.0"\n\n[build]\nsourceRoots = ["src"]\n');
		File.saveContent(suitePath, [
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
			entryPath = Path.join([writtenRoot, TestEntry.MODULE + ".hx"]),
			generated = File.getContent(entryPath);

		expect(generated.indexOf("import std.test.Expect;") >= 0,
			'Expected Expect import in generated entry:\n$generated');
		expect(generated.indexOf('new TestCase("Suite.plain", Suite.plain)') >= 0,
			'Missing plain TestCase:\n$generated');
		expect(generated.indexOf('new TestCase("Suite.withResultOk", () -> switch Suite.withResultOk()') >= 0,
			'Missing withResultOk wrapper:\n$generated');
		expect(generated.indexOf('new TestCase("Suite.withResultErr", () -> switch Suite.withResultErr()') >= 0,
			'Missing withResultErr wrapper:\n$generated');
		expect(generated.indexOf('new TestCase("custom display name", Suite.renamed)') >= 0,
			'Missing renamed TestCase:\n$generated');
		expect(generated.indexOf('new TestCase("Suite.skipped", Suite.skipped, "not ready")') >= 0,
			'Missing skipped TestCase:\n$generated');
		expect(generated.indexOf('new TestCase("Suite.skippedBare", Suite.skippedBare, "")') >= 0,
			'Missing skippedBare TestCase:\n$generated');
		expect(generated.indexOf('new TestCase("named skip", Suite.skippedNamed, "wip")') >= 0,
			'Missing skippedNamed TestCase:\n$generated');
		expect(generated.indexOf('new TestCase("Suite.customTimeout", Suite.customTimeout, null, 2000)') >= 0,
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
		expect(FileSystem.exists(outputHl), 'Compiled test bytecode was not written to $outputHl');

		var sdk = Sdk.current() ?? Sdk.ofCheckout(Sys.getCwd()),
			hl = HashLinkPath.executable(sdk);

		var all = runProcess(hl, [outputHl]);
		expect(all.code == 1, 'Expected full run to exit 1 (withResultErr fails), got ${all.code}:\n${all.output}');
		expect(all.output.indexOf("FAIL Suite.withResultErr") >= 0, 'Missing FAIL Suite.withResultErr:\n${all.output}');
		expect(all.output.indexOf("test returned Err(boom)") >= 0, 'Missing Err(boom) message:\n${all.output}');
		expect(all.output.indexOf("SKIP Suite.skipped: not ready") >= 0, 'Missing SKIP Suite.skipped:\n${all.output}');
		expect(all.output.indexOf("SKIP Suite.skippedBare\n") >= 0, 'Missing SKIP Suite.skippedBare:\n${all.output}');
		expect(all.output.indexOf("SKIP named skip: wip") >= 0, 'Missing SKIP named skip:\n${all.output}');
		expect(all.output.indexOf("4 passed, 1 failed, 3 skipped") >= 0, 'Unexpected summary:\n${all.output}');

		var okOnly = runProcess(hl, [outputHl, "--filter", "withResultOk"]);
		expect(okOnly.code == 0 && okOnly.output.indexOf("1 passed, 0 failed") >= 0,
			'Expected withResultOk to pass:\n${okOnly.output}');

		var renamedOnly = runProcess(hl, [outputHl, "--filter", "custom display name"]);
		expect(renamedOnly.code == 0 && renamedOnly.output.indexOf("1 passed, 0 failed") >= 0,
			'Expected custom display name filter to pass:\n${renamedOnly.output}');

		var skippedOnly = runProcess(hl, [outputHl, "--filter", "skip"]);
		expect(skippedOnly.code == 0 && skippedOnly.output.indexOf("0 passed, 0 failed, 3 skipped") >= 0,
			'Expected skipped tests not to run or fail:\n${skippedOnly.output}');

		var timeoutOnly = runProcess(hl, [outputHl, "--filter", "customTimeout"]);
		expect(timeoutOnly.code == 0 && timeoutOnly.output.indexOf("1 passed, 0 failed") >= 0,
			'Expected customTimeout to pass:\n${timeoutOnly.output}');
	}

	static function verifyInvalidMetadataRejected(work:String):Void {
		var badDir = Path.join([work, "bad"]);
		FileSystem.createDirectory(badDir);
		var cases = [
			{name: "BadTimeoutZero.hx", code: '@:test(timeout = 0) function t():Void {}'},
			{name: "BadOption.hx", code: '@:test(unknown = 1) function t():Void {}'},
			{name: "BadReturn.hx", code: '@:test function t():Int return 1;'},
			{name: "BadResultValue.hx", code: '@:test function t():Result<Int, String> return Ok(1);'}
		];
		for (item in cases) {
			var path = Path.join([badDir, item.name]);
			File.saveContent(path, item.code + "\n");
			var rejected = false;
			try TestEntry.discover([path], ["hl"]) catch (_:UsageError) rejected = true;
			expect(rejected, 'Expected UsageError for ${item.name}');
		}
	}

	static function runProcess(program:String, args:Array<String>):{code:Int, output:String} {
		var process = new Process(program, args),
			stdout = process.stdout.readAll().toString(),
			stderr = process.stderr.readAll().toString(),
			code = process.exitCode() ?? -1;
		process.close();
		return {code: code, output: (stdout + stderr).split("\r\n").join("\n")};
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new Exception(message);

	static function remove(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				remove(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else
			FileSystem.deleteFile(path);
	}
}
