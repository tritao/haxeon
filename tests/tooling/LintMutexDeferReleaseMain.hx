import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;

/**
 * `haxeon lint --only mutex-defer-release` flags zero-argument `<receiver>.acquire()` calls on `std.thread.Mutex`
 * values that have no matching `.release()` call in the same function/lambda body, with zero false positives on
 * `std.thread.Semaphore.acquire()`, custom classes, static `acquire()` helpers, `tryAcquire()`, `with()`, or deferred
 * / manual releases.
 */
class LintMutexDeferReleaseMain {
	static function main():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-mutex-defer-release-" + SystemRandom.next(0x7fffffff)
		]);
		write(base, "materia.workspace.toml", [
			'version = 1',
			'',
			'[[projects]]',
			'path = "app/haxeon.toml"',
			'name = "app"',
			''
		].join("\n"));
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'import std.thread.Mutex;',
			'import std.thread.Semaphore;',
			'',
			'class OtherLock {',
			'	public function new() {}',
			'	public function acquire():Void {}',
			'}',
			'',
			'class StaticHelper {',
			'	public static function acquire():Void {}',
			'}',
			'',
			'class Worker {',
			'	final lock = new Mutex();',
			'	static final shared = new Mutex();',
			'	public function new() {}',
			'',
			'	public function badLocal(m:Mutex):Void {',
			'		m.acquire();', // line 21
			'	}',
			'',
			'	public function badField():Void {',
			'		this.lock.acquire();', // line 25
			'	}',
			'',
			'	public function badLambda(m:Mutex):() -> Void {',
			'		m.acquire();', // line 29
			'		return () -> m.release();',
			'	}',
			'',
			'	public function badWrongReceiver(a:Mutex, b:Mutex):Void {',
			'		a.acquire();', // line 34
			'		defer b.release();',
			'	}',
			'',
			'	public function badStaticField():Void {',
			'		shared.acquire();', // line 39
			'	}',
			'',
			'	public function okDefer(m:Mutex):Void {',
			'		m.acquire();',
			'		defer m.release();',
			'	}',
			'',
			'	public function okDeferBlock():Void {',
			'		this.lock.acquire();',
			'		defer { this.lock.release(); }',
			'	}',
			'',
			'	public function okManual(m:Mutex):Void {',
			'		m.acquire();',
			'		m.release();',
			'	}',
			'',
			'	public function okStaticField():Void {',
			'		shared.acquire();',
			'		defer shared.release();',
			'	}',
			'',
			'	public function okTryAcquire(m:Mutex):Bool {',
			'		return m.tryAcquire();',
			'	}',
			'',
			'	public function okWith(m:Mutex):Int {',
			'		return m.with(() -> 42);',
			'	}',
			'',
			'	public function okSemaphore(sem:Semaphore):Void {',
			'		sem.acquire();',
			'	}',
			'',
			'	public function okOtherAndStatic():Void {',
			'		final other = new OtherLock();',
			'		other.acquire();',
			'		StaticHelper.acquire();',
			'	}',
			'}',
			'',
			'class SharedBuffer {',
			'	static final mutex = new Mutex();',
			'	final guard = new Mutex();',
			'	public function new() {}',
			'',
			'	public static function acquire():Int {',
			'		mutex.acquire();',
			'		return 1;',
			'	}',
			'',
			'	public static function release():Void {',
			'		mutex.release();',
			'	}',
			'',
			'	public function acquireSlot():Void {',
			'		this.guard.acquire();',
			'	}',
			'',
			'	public function releaseSlot():Void {',
			'		this.guard.release();',
			'	}',
			'',
			'	public function lockState():Void {',
			'		this.guard.acquire();',
			'	}',
			'',
			'	public function unlockState():Void {',
			'		this.guard.release();',
			'	}',
			'',
			'	public function enterScope():Void {',
			'		this.guard.acquire();',
			'	}',
			'',
			'	public function exitScope():Void {',
			'		this.guard.release();',
			'	}',
			'',
			'	public function lock():Void {',
			'		this.guard.acquire();',
			'	}',
			'',
			'	public function badWork():Void {',
			'		this.guard.acquire();', // line 124
			'	}',
			'',
			'	public function badLockAndForget():Void {',
			'		this.guard.acquire();', // line 128
			'	}',
			'}',
			'',
			'class LockAndRun {',
			'	final lock = new Mutex();',
			'	public function new() {}',
			'',
			'	public function lockAndProcess():Void {',
			'		this.lock.acquire();', // line 137
			'	}',
			'',
			'	public function release():Void {',
			'		this.lock.release();',
			'	}',
			'}',
			'',
			'function main():Void {',
			'	final m = new Mutex();',
			'	final sem = new Semaphore(1);',
			'	final w = new Worker();',
			'	w.badLocal(m);',
			'	w.badField();',
			'	final release = w.badLambda(m);',
			'	release();',
			'	w.badWrongReceiver(m, m);',
			'	w.badStaticField();',
			'	w.okDefer(m);',
			'	w.okDeferBlock();',
			'	w.okManual(m);',
			'	w.okStaticField();',
			'	trace(w.okTryAcquire(m));',
			'	trace(w.okWith(m));',
			'	w.okSemaphore(sem);',
			'	w.okOtherAndStatic();',
			'	trace(SharedBuffer.acquire());',
			'	SharedBuffer.release();',
			'	final sb = new SharedBuffer();',
			'	sb.acquireSlot();',
			'	sb.releaseSlot();',
			'	sb.lockState();',
			'	sb.unlockState();',
			'	sb.enterScope();',
			'	sb.exitScope();',
			'	sb.lock();',
			'	sb.releaseSlot();',
			'	sb.badWork();',
			'	sb.badLockAndForget();',
			'	final lar = new LockAndRun();',
			'	lar.lockAndProcess();',
			'	lar.release();',
			'}',
			''
		].join("\n"));
		var mainPath = Paths.join([base, "app/src/app/Main.hx"]);
		var workspacePath = Paths.join([base, "materia.workspace.toml"]);

		var report = TypedLint.find("mutex-defer-release", [mainPath], "/");
		assertFindings("TypedLint.find", mainPath, report);

		var wsReport = TypedLint.findWorkspace("mutex-defer-release", workspacePath, [], base, "stdlib");
		assertFindings("TypedLint.findWorkspace", mainPath, wsReport);

		// Opt-in: NOT enabled by default, `--only style`, `--only correctness`, or `--all`.
		var ran:Array<String> = [];
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran.push(rule);
			return 1;
		}
		if (LintCommand.run([mainPath], null, typedRules) != 0 || ran.length != 0)
			throw 'default lint must not run opt-in mutex-defer-release (ran $ran)';
		LintCommand.run(["--only", "style", mainPath], null, typedRules);
		if (ran.indexOf("mutex-defer-release") >= 0)
			throw '--only style must not run opt-in mutex-defer-release (ran $ran)';
		LintCommand.run(["--only", "correctness", mainPath], null, typedRules);
		if (ran.indexOf("mutex-defer-release") >= 0)
			throw '--only correctness must not run opt-in mutex-defer-release (ran $ran)';
		ran = [];
		LintCommand.run(["--all", mainPath], null, typedRules);
		if (ran.indexOf("mutex-defer-release") >= 0)
			throw '--all must not run opt-in mutex-defer-release (ran $ran)';
		ran = [];
		var status = LintCommand.run(["--only", "mutex-defer-release", mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "mutex-defer-release")
			throw '--only mutex-defer-release did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "mutex-defer-release", mainPath], null, typedRules),
			"has no fix");

		// Clean file with Semaphore, static acquire, and deferred Mutex passes.
		write(base, "clean/haxeon.toml",
			'version = 1\nentry = "clean.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "clean"\n');
		write(base, "clean/src/clean/Main.hx", [
			'package clean;',
			'',
			'import std.thread.Mutex;',
			'import std.thread.Semaphore;',
			'',
			'class Foo { public static function acquire():Void {} }',
			'',
			'function main():Void {',
			'	final m = new Mutex();',
			'	m.acquire();',
			'	defer m.release();',
			'	final done = new Semaphore(1);',
			'	done.acquire();',
			'	Foo.acquire();',
			'}',
			''
		].join("\n"));
		var cleanReport = TypedLint.find("mutex-defer-release", [Paths.join([base, "clean/src/clean/Main.hx"])], "/");
		if (cleanReport.failed || cleanReport.lines.length != 0)
			throw 'Expected clean file to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}';

		removeTree(base);
		println("PASS: haxeon lint --only mutex-defer-release flags only unreleased std.thread.Mutex acquires");
	}

	static function assertFindings(label:String, mainPath:String,
			report:{final failed:Bool, final lines:Array<String>}):Void {
		if (report.failed)
			throw '$label: Main.hx types, but the rule says it failed:\n${report.lines.join("\n")}';
		if (report.lines.length != 8)
			throw '$label: Expected 8 mutex-defer-release findings, got ${report.lines.length}:\n${report.lines.join("\n")}';
		var expected = [
			{line: 21, receiver: "m"},
			{line: 25, receiver: "this.lock"},
			{line: 29, receiver: "m"},
			{line: 34, receiver: "a"},
			{line: 39, receiver: "Worker.shared"},
			{line: 124, receiver: "this.guard"},
			{line: 128, receiver: "this.guard"},
			{line: 137, receiver: "this.lock"}
		];
		for (i in 0...expected.length) {
			var line = report.lines[i];
			var prefix = '$mainPath:${expected[i].line}: "${expected[i].receiver}.acquire()" has no matching ';
			if (!line.startsWith(prefix))
				throw '$label: Finding $i expected prefix "$prefix", got "$line"';
		}
	}

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (message == null || !message.contains(fragment))
			throw 'Expected an error mentioning "$fragment", got ${message == null ? "none" : message}';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else {
			HostFiles.deleteFile(path);
		}
	}
}
