import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import tools.LintCommand;
import tools.TypedLint;

/**
 * `haxeon lint --only escaping-closure` names each closure parameter its function keeps past the call without marking it
 * `@:escaping` (the compiler's warning W1008, ADR 0015): stored, returned, or captured by a closure that may outlive the call.
 * One that is only called, compared with null, passed to a parameter that does not keep it, or captured by a lambda so passed
 * is not; nor is a nullable one. The rule is opt-in, and `--fix` marks each parameter it names, after which it names none.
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
			'$mainPath:18: Closure parameter "run" is returned, but it is not marked @:escaping',
			'$mainPath:21: Closure parameter "run" is captured by a closure that may outlive the call, but it is not marked @:escaping',
			'$mainPath:7: Closure parameter "make" is stored, but it is not marked @:escaping'
		];
		expected.sort(Reflect.compare);
		expect("Main.hx", lines, expected);
		if (report.failed)
			throw "Main.hx types, but the rule says it failed";

		var ran:Null<String> = null, fixed:Null<Bool> = null;
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran = rule;
			fixed = fix;
			return 1;
		}
		var status = LintCommand.run([mainPath], null, typedRules);
		if (ran != null || status != 0)
			throw 'A plain lint ran the opt-in rule (status $status)';
		status = LintCommand.run(["--only", "escaping-closure", mainPath], null, typedRules);
		if (status != 1 || ran != "escaping-closure" || fixed != false)
			throw '--only escaping-closure did not run the rule (status $status, ran $ran)';
		LintCommand.run(["--fix", "--only", "escaping-closure", mainPath], null, typedRules);
		if (fixed != true)
			throw "--fix --only escaping-closure did not ask the rule to fix";

		if (TypedLint.run("escaping-closure", [mainPath], "/", "stdlib", true) != 0)
			throw "The fix failed";
		var source = File.getContent(mainPath);
		for (marked in ["new(@:escaping make:", "returns(@:escaping run:", "captures(@:escaping run:"])
			if (source.indexOf(marked) < 0)
				throw 'The fix did not write "$marked":\n$source';
		if (source.indexOf("calls(@:escaping") >= 0 || source.indexOf("forwards(@:escaping") >= 0)
			throw 'The fix marked a parameter that does not escape:\n$source';
		var after = TypedLint.find("escaping-closure", [mainPath], "/");
		expect("Main.hx after the fix", after.lines, []);
		Sys.println("PASS: haxeon lint --only escaping-closure names each closure parameter its function keeps, and --fix marks it @:escaping");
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
