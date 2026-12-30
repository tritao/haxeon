import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;

/**
 * `haxeon lint --only no-typedef-mutation` reports in-place field mutations (`a.x = ...`, `a.x += ...`, `a.x++`, `--a.x`,
 * `holder.frame.x = ...`) on anonymous structural `typedef` objects (`TAnonymous`), and does NOT flag reads, class fields,
 * struct values or fields, Dynamic objects, Maps, updates (`a with {x: 1}`), or reassigning a local variable holding a typedef. The rule is opt-in and
 * has no fix.
 */
class LintNoTypedefMutationMain {
	static function main():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-no-typedef-mutation-" + SystemRandom.next(0x7fffffff)
		]);
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'typedef Point = {',
			'	x:Int,',
			'	y:Int',
			'}',
			'',
			'typedef Frame = {',
			'	pos:Point',
			'}',
			'',
			'class Box {',
			'	public var x:Int;',
			'	public var s:Vec;',
			'',
			'	public function new(x:Int, s:Vec) {',
			'		this.x = x;',
			'		this.s = s;',
			'	}',
			'}',
			'',
			'struct Vec {',
			'	public var x:Int;',
			'	public var y:Int;',
			'',
			'	public function new(x:Int, y:Int) {',
			'		this.x = x;',
			'		this.y = y;',
			'	}',
			'}',
			'',
			'class Holder {',
			'	public var frame:Point;',
			'',
			'	public function new(frame:Point) {',
			'		this.frame = frame;',
			'	}',
			'}',
			'',
			'function mutateTypedef(a:Point, holder:Holder, nested:Frame):Void {',
			'	a.x = 1;',
			'	a.x += 1;',
			'	a.x++;',
			'	--a.y;',
			'	holder.frame.x = 1;',
			'	nested.pos.y = 2;',
			'}',
			'',
			'function allowed(a:Point, c:Box, dyn:Dynamic, m:Map<String, Int>):Int {',
			'	var v = a.x;',
			'	a = {x: 2, y: 3};',
			'	c.x = 1;',
			'	c.x += 2;',
			'	c.x++;',
			'	var s = new Vec(1, 2);',
			'	s = new Vec(3, 4);',
			'	c.s = new Vec(5, 6);',
			'	c.s.x = 7;',
			'	dyn.x = 1;',
			'	m.set("a", 1);',
			'	a = a with {x: 4};',
			'	s = s with {y: 8};',
			'	return v + a.x + c.x + s.x;',
			'}',
			'',
			'function main():Void {',
			'	var p:Point = {x: 0, y: 0};',
			'	var f:Frame = {pos: p};',
			'	var h = new Holder(p);',
			'	mutateTypedef(p, h, f);',
			'	var c = new Box(0, new Vec(0, 0));',
			'	trace(allowed(p, c, {}, new Map()));',
			'}',
			''
		].join("\n"));
		var mainPath = Paths.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("no-typedef-mutation", [mainPath], "/");
		if (report.failed)
			throw 'Main.hx types, but the rule says it failed:\n${report.lines.join("\n")}';
		if (report.lines.length != 6)
			throw 'Expected 6 no-typedef-mutation findings, got ${report.lines.length}:\n${report.lines.join("\n")}';
		var expectedLines = [41, 42, 43, 44, 45, 46];
		for (i in 0...expectedLines.length) {
			var line = report.lines[i];
			var prefix = '$mainPath:${expectedLines[i]}: mutating field "';
			if (!line.startsWith(prefix))
				throw 'Finding $i expected prefix "$prefix", got "$line"';
		}

		// Opt-in: NOT enabled by default, `--only style`, `--only correctness`, or `--all`.
		var ran:Array<String> = [];
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran.push(rule);
			return 1;
		}
		if (LintCommand.run([mainPath], null, typedRules) != 0 || ran.length != 0)
			throw 'default lint must not run opt-in no-typedef-mutation (ran $ran)';
		LintCommand.run(["--only", "style", mainPath], null, typedRules);
		if (ran.indexOf("no-typedef-mutation") >= 0)
			throw '--only style must not run opt-in no-typedef-mutation (ran $ran)';
		LintCommand.run(["--only", "correctness", mainPath], null, typedRules);
		if (ran.indexOf("no-typedef-mutation") >= 0)
			throw '--only correctness must not run opt-in no-typedef-mutation (ran $ran)';
		ran = [];
		LintCommand.run(["--all", mainPath], null, typedRules);
		if (ran.indexOf("no-typedef-mutation") >= 0)
			throw '--all must not run opt-in no-typedef-mutation (ran $ran)';
		ran = [];
		var status = LintCommand.run(["--only", "no-typedef-mutation", mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "no-typedef-mutation")
			throw '--only no-typedef-mutation did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "no-typedef-mutation", mainPath], null, typedRules),
			"has no fix");

		// Manifest opt-in via `[lint] enable = ["no-typedef-mutation"]`.
		write(base, "app/haxeon.toml", [
			'version = 1',
			'entry = "app.Main"',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "app"',
			'',
			'[lint]',
			'preset = "default"',
			'enable = ["no-typedef-mutation"]',
			''
		].join("\n"));
		ran = [];
		status = LintCommand.run([mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "no-typedef-mutation")
			throw 'manifest enable=["no-typedef-mutation"] did not run the rule (status $status, ran $ran)';

		// Clean file with no typedef mutations passes.
		write(base, "clean/haxeon.toml",
			'version = 1\nentry = "clean.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "clean"\n');
		write(base, "clean/src/clean/Main.hx", [
			'package clean;',
			'',
			'typedef Point = {x:Int, y:Int}',
			'',
			'function move(p:Point, dx:Int):Point',
			'	return {x: p.x + dx, y: p.y};',
			'',
			'function main():Void {',
			'	var p:Point = {x: 1, y: 2};',
			'	p = move(p, 3);',
			'	trace(p.x);',
			'}',
			''
		].join("\n"));
		var cleanReport = TypedLint.find("no-typedef-mutation", [Paths.join([base, "clean/src/clean/Main.hx"])], "/");
		if (cleanReport.failed || cleanReport.lines.length != 0)
			throw 'Expected clean file to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}';

		// Clean up temp directory.
		removeTree(base);
		println("PASS: haxeon lint --only no-typedef-mutation flags typedef field mutations with zero false positives");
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
