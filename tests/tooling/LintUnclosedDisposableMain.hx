import cli.lint.LintCommand;
import cli.lint.TypedLint;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only unclosed-disposable` flags local variables initialized from freshly constructed or call-returned
 * `std.Disposable` values that are never disposed/closed and never escape, with zero false positives on `dispose()`,
 * `close()`, `defer x.dispose()`, returns, field storage, array push, call arguments, aliasing, or borrowed locals.
 */
class LintUnclosedDisposableMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-unclosed-disposable-" + Std.random(0x7fffffff)]);
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'import std.Disposable;',
			'',
			'interface SubDisposable extends Disposable {}',
			'',
			'class Handle implements Disposable {',
			'	public var tag:Int;',
			'	public function new(tag:Int) {',
			'		this.tag = tag;',
			'	}',
			'	public function read():Int return tag;',
			'	public function close():Void {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'class SubHandle extends Handle implements SubDisposable {',
			'	public function new(tag:Int) super(tag);',
			'}',
			'',
			'class Factory {',
			'	public function new() {}',
			'	public function open():Handle return new Handle(7);',
			'}',
			'',
			'function openHandle():Handle return new Handle(1);',
			'function consume(h:Handle):Int return h.read();',
			'',
			'class Owner {',
			'	public var saved:Handle;',
			'	public var list:Array<Handle> = [];',
			'	public function new(h:Handle) {',
			'		this.saved = h;',
			'	}',
			'',
			'	public function leaked():Void {',
			'		var a = new Handle(1);', // line 37 — leaked new
			'		trace(a.read());',
			'		final b = openHandle();', // line 39 — leaked call
			'		trace(b.tag);',
			'		var f = new Factory();',
			'		var c = f.open();', // line 42 — leaked factory method
			'		trace(c.read());',
			'		var d = new SubHandle(4);', // line 44 — leaked subclass/sub-interface
			'		trace(d.read());',
			'	}',
			'',
			'	public function allowed(borrowedParam:Handle):Handle {',
			'		var disposed = new Handle(1);',
			'		disposed.dispose();',
			'		var closed = new Handle(2);',
			'		closed.close();',
			'		var deferred = new Handle(3);',
			'		defer deferred.dispose();',
			'		var stored = new Handle(4);',
			'		this.saved = stored;',
			'		var pushed = new Handle(5);',
			'		list.push(pushed);',
			'		var passed = new Handle(6);',
			'		trace(consume(passed));',
			'		var aliased = new Handle(7);',
			'		var alias = aliased;',
			'		alias.dispose();',
			'		var borrowedField = this.saved;',
			'		var borrowedLocal = borrowedParam;',
			'		trace(borrowedField.read() + borrowedLocal.read());',
			'		final scope = new Scope();',
			'		defer scope.dispose();',
			'		var ownedByScope = new Handle(9);',
			'		scope.own(ownedByScope);',
			'		var addedToScope = new Handle(10);',
			'		scope.add(addedToScope);',
			'		var dynBoxed = new Handle(11);',
			'		var dynList:Array<Dynamic> = [];',
			'		dynList.push(dynBoxed);',
			'		var compList = [for (i in 0...2) {',
			'			var item = new Handle(12 + i);',
			'			item;',
			'		}];',
			'		for (item in compList) item.dispose();',
			'		trace(maybeHandle(true)?.read());',
			'		var returned = new Handle(8);',
			'		return returned;',
			'	}',
			'}',
			'',
			'function maybeHandle(present:Bool):Null<Handle> return present ? new Handle(2) : null;',
			'',
			'class Scope {',
			'	final items:Array<Disposable> = [];',
			'	public function new() {}',
			'	public function own(item:Disposable):Void items.push(item);',
			'	public function add(item:Disposable):Void items.push(item);',
			'	public function dispose():Void for (item in items) item.dispose();',
			'}',
			'',
			'function main():Void {',
			'	var root = new Handle(0);',
			'	defer root.dispose();',
			'	var o = new Owner(root);',
			'	o.leaked();',
			'	var r = o.allowed(root);',
			'	defer r.dispose();',
			'}',
			''
		].join("\n"));
		var mainPath = Path.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("unclosed-disposable", [mainPath], "/");
		if (report.failed)
			throw 'Main.hx types, but the rule says it failed:\n${report.lines.join("\n")}';
		if (report.lines.length != 4)
			throw 'Expected 4 unclosed-disposable findings, got ${report.lines.length}:\n${report.lines.join("\n")}';
		var expected = [
			{line: 37, name: "a"},
			{line: 39, name: "b"},
			{line: 42, name: "c"},
			{line: 44, name: "d"}
		];
		for (i in 0...expected.length) {
			var line = report.lines[i];
			var prefix = '$mainPath:${expected[i].line}: local "${expected[i].name}" of Disposable type ';
			if (!StringTools.startsWith(line, prefix))
				throw 'Finding $i expected prefix "$prefix", got "$line"';
		}

		// Opt-in: NOT enabled by default, `--only style`, `--only correctness`, or `--all`.
		var ran:Array<String> = [];
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran.push(rule);
			return 1;
		}
		if (LintCommand.run([mainPath], null, typedRules) != 0 || ran.length != 0)
			throw 'default lint must not run opt-in unclosed-disposable (ran $ran)';
		LintCommand.run(["--only", "style", mainPath], null, typedRules);
		if (ran.indexOf("unclosed-disposable") >= 0)
			throw '--only style must not run opt-in unclosed-disposable (ran $ran)';
		LintCommand.run(["--only", "correctness", mainPath], null, typedRules);
		if (ran.indexOf("unclosed-disposable") >= 0)
			throw '--only correctness must not run opt-in unclosed-disposable (ran $ran)';
		ran = [];
		LintCommand.run(["--all", mainPath], null, typedRules);
		if (ran.indexOf("unclosed-disposable") >= 0)
			throw '--all must not run opt-in unclosed-disposable (ran $ran)';
		ran = [];
		var status = LintCommand.run(["--only", "unclosed-disposable", mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "unclosed-disposable")
			throw '--only unclosed-disposable did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "unclosed-disposable", mainPath], null, typedRules),
			"has no fix");

		// Clean file passes.
		write(base, "clean/haxeon.toml",
			'version = 1\nentry = "clean.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "clean"\n');
		write(base, "clean/src/clean/Main.hx", [
			'package clean;',
			'',
			'import std.Disposable;',
			'',
			'class Res implements Disposable {',
			'	public function new() {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'function main():Void {',
			'	final r = new Res();',
			'	defer r.dispose();',
			'}',
			''
		].join("\n"));
		var cleanReport = TypedLint.find("unclosed-disposable", [Path.join([base, "clean/src/clean/Main.hx"])], "/");
		if (cleanReport.failed || cleanReport.lines.length != 0)
			throw 'Expected clean file to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}';

		removeTree(base);
		Sys.println("PASS: haxeon lint --only unclosed-disposable flags leaked Disposables with zero false positives");
	}

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			message = Std.string(error);
		if (message == null || message.indexOf(fragment) < 0)
			throw 'Expected an error mentioning "$fragment", got ${message == null ? "none" : message}';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, content);
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else {
			FileSystem.deleteFile(path);
		}
	}
}
