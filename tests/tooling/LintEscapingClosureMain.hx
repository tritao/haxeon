import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import tools.LintCommand;
import tools.TypedLint;

/**
 * `haxeon lint --only escaping-closure` names each function-typed parameter that its function does more with than call or
 * compare with null: stores, returns, captures in a closure or passes on (ADR 0015 counts them). A nullable function parameter
 * is not one, and a parameter that is only called is not reported. The rule is opt-in and has no fix.
 */
class LintEscapingClosureMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-escaping-closure-" + Std.random(0x7fffffff)]);
		write(base, "app/haxeon.json",
			'{"version":1,"package":{"name":"app"},"entry":"app.Main","sourceRoots":["src"]}');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'class Holder {',
			'	var kept:() -> Int;',
			'',
			'	public function new(make:() -> Int) {',
			'		kept = make;',
			'	}',
			'}',
			'',
			'function calls(run:() -> Int):Int',
			'	return run() + run();',
			'',
			'function checks(run:() -> Int):Int',
			'	return run == null ? 0 : run();',
			'',
			'function returns(run:() -> Int):() -> Int',
			'	return run;',
			'',
			'function captures(run:() -> Int):() -> Int',
			'	return () -> run() + 1;',
			'',
			'function forwards(run:() -> Int):Int',
			'	return calls(run);',
			'',
			'function optional(run:Null<() -> Int>):Null<() -> Int>',
			'	return run;',
			'',
			'function main() {',
			'	var one = () -> 1;',
			'	trace(calls(one) + checks(one) + returns(one)() + captures(one)() + forwards(one));',
			'	trace(new Holder(one));',
			'	trace(optional(one));',
			'}',
			''
		].join("\n"));
		var mainPath = Path.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("escaping-closure", [mainPath], "/");
		var lines = report.lines.copy();
		lines.sort(Reflect.compare);
		var expected = [
			'$mainPath:17: closure parameter "run" escapes: it is returned',
			'$mainPath:20: closure parameter "run" is captured by a closure',
			'$mainPath:23: closure parameter "run" is passed on to another call',
			'$mainPath:6: closure parameter "make" escapes: it is stored'
		];
		expected.sort(Reflect.compare);
		expect("Main.hx", lines, expected);
		if (report.failed)
			throw "Main.hx types, but the rule says it failed";

		var ran:Null<String> = null;
		function typedRules(rule:String, files:Array<String>):Int {
			ran = rule;
			return 1;
		}
		var status = LintCommand.run([mainPath], null, typedRules);
		if (ran != null || status != 0)
			throw 'A plain lint ran the opt-in rule (status $status)';
		status = LintCommand.run(["--only", "escaping-closure", mainPath], null, typedRules);
		if (status != 1 || ran != "escaping-closure")
			throw '--only escaping-closure did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "escaping-closure", mainPath], null, typedRules),
			"has no fix");
		Sys.println("PASS: haxeon lint --only escaping-closure names each closure parameter its function keeps, captures or passes on");
	}

	static function expect(label:String, actual:Array<String>, expected:Array<String>):Void
		if (actual.join("\n") != expected.join("\n"))
			throw '$label: expected\n${expected.join("\n")}\ngot\n${actual.join("\n")}';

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
}
