import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * ADR 0015's per-package default: the source roots `--escaping-closures` names (a project's packages', unless a manifest sets
 * `closureParameters = "borrowed"`) let its function-typed parameters be kept without `@:escaping`, while a package not named, and
 * always the standard library, keeps the rule. Its function types stay the types other packages write: the mark counts only on
 * a function-typed argument. Where such a method stands for a method of a checked package, an override or an interface
 * implementation, it is checked against that method, since its callers may pass a closure that lives only as long as the call.
 * A lambda typed against a function type follows that type, not its own package.
 */
class EscapingByDefaultMain {
	static final checkedRoot = "/escaping-by-default/checked";
	static final defaultRoot = "/escaping-by-default/app";

	/** The checked package's modules, by name. */
	static final checked = [
		"Runner" => "package checked;\ninterface Runner { function run(task:() -> Void):Void; }",
		"Visitor"
			=> "package checked;\nclass Visitor {\n  public function new() {}\n  public function visit(each:Int->Void):Void each(1);\n}",
		"Walk" => "package checked;\nclass Walk {\n"
			+ "  public static function each(values:Array<Int>, step:(value:Int, next:() -> Void) -> Void):Void\n"
			+ "    for (value in values) step(value, () -> {});\n"
			+ "  public static function sortWith(values:Array<Int>, order:Int->Int->Int):Void values.sort(order);\n}"
	];

	static final keeps = [
		"import checked.Walk;",
		"class Holder {",
		"  var kept:Null<() -> Int> = null;",
		"  public function new() {}",
		"  public function hold(make:() -> Int):Void kept = make;",
		"  public function call():Int return kept == null ? 0 : kept();",
		"}",
		"function returns(run:() -> Int):() -> Int return run;",
		"function captures(run:() -> Int):() -> Int return () -> run() + 1;",
		"function forwards(run:() -> Int):Void new Holder().hold(run);",
		"typedef Compare = (a:Int, b:Int) -> Int;",
		"function order(a:Int, b:Int):Int return a - b;",
		"function orderFloat(a:Float, b:Float):Int return a < b ? -1 : a > b ? 1 : 0;",
		"function main():Int {",
		"  var holder = new Holder();",
		"  holder.hold(() -> 2);",
		"  var values = [3, 1, 2];",
		"  Walk.sortWith(values, order);",
		"  var plain:(Int, Int) -> Int = order;",
		"  Walk.sortWith(values, plain);",
		"  Walk.sortWith(values, orderFloat);",
		"  var widened:(Int, Int) -> Int = orderFloat;",
		"  values.sort(plain);",
		"  values.sort(order);",
		"  var named:Compare = order;",
		"  values.sort(named);",
		"  var comparators:Array<(Int, Int) -> Int> = [plain];",
		"  var same:Array<(Int, Int) -> Int> = comparators;",
		"  forwards(() -> 1);",
		"  return holder.call() + returns(() -> 3)() + captures(() -> 4)() + values[0] + plain(2, 1);",
		"}"
	];

	static function main():Void {
		// In a defaulting package the bodies that keep their closures compile, and run.
		var compiler = configured([defaultRoot + "/src"]);
		update(compiler, keeps);
		expect(compile(compiler), []);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 2 + 3 + 5 + 1 + 1)
			throw "the defaulting program computed the wrong value";

		// Not named, the same root keeps the rule, as does a root that only shares its name's beginning.
		compiler = configured([defaultRoot + "/sr"]);
		update(compiler, keeps);
		expect(compile(compiler), [
			'Closure parameter "make" is stored',
			'Closure parameter "run" is returned',
			'Closure parameter "run" is captured by a closure that may outlive the call'
		]);
		compiler = configured([]);
		update(compiler, keeps);
		expect(compile(compiler), [
			'Closure parameter "make" is stored',
			'Closure parameter "run" is returned',
			'Closure parameter "run" is captured by a closure that may outlive the call'
		]);

		// The empty name reaches every module but the standard library's.
		compiler = configured([""]);
		update(compiler, keeps);
		expect(compile(compiler), []);

		// Standing for a checked package's method, a default-escaping parameter is checked against it.
		expect(compileWith([
			"import checked.Runner;",
			"class Keeper implements Runner {",
			"  var task:Null<() -> Void> = null;",
			"  public function new() {}",
			"  public function run(task:() -> Void):Void this.task = task;",
			"}",
			"function main():Int return 0;"
		]), ['Closure parameter "task" is stored, but "checked.Runner.run"']);
		expect(compileWith([
			"import checked.Visitor;",
			"class Saver extends Visitor {",
			"  var each:Null<Int->Void> = null;",
			"  override public function visit(each:Int->Void):Void this.each = each;",
			"}",
			"function main():Int return 0;"
		]), ['Closure parameter "each" is stored, but "checked.Visitor.visit"']);
		expect(compileWith([
			"import checked.Runner;",
			"class Caller implements Runner {",
			"  public function new() {}",
			"  public function run(task:() -> Void):Void task();",
			"}",
			"function main():Int return 0;"
		]), []);

		// A lambda typed against a checked function type follows it: its `next` is borrowed.
		expect(compileWith([
			"import checked.Walk;",
			"var saved:Null<() -> Void> = null;",
			"function main():Int {",
			"  Walk.each([1, 2], (value, next) -> saved = next);",
			"  return 0;",
			"}"
		]), ['Closure parameter "next" is']);
		Sys.println("PASS: a package's closure parameters escape by default where it says so, and are checked where they stand for a checked method");
	}

	/** A compiler with the checked package and the application's, whose roots in `escaping` escape by default. */
	static function configured(escaping:Array<String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = compiler.options.withEscapingClosures(escaping);
		for (name => source in checked)
			compiler.update('checked/$name.hx', source, 'checked.$name', '$checkedRoot/src/checked/$name.hx');
		return compiler;
	}

	static function update(compiler:Compiler, lines:Array<String>):Void
		compiler.update("Main.hx", lines.join("\n"), null, defaultRoot + "/src/Main.hx");

	static function compileWith(lines:Array<String>):Array<Diagnostic> {
		var compiler = configured([defaultRoot + "/src"]);
		update(compiler, lines);
		return compile(compiler);
	}

	/** The E1034 errors of compiling `Main`, or none when it compiles; any other error fails the test. */
	static function compile(compiler:Compiler):Array<Diagnostic> {
		try
			compiler.compile("Main")
		catch (error:CompileError) {
			for (diagnostic in error.diagnostics)
				if (diagnostic.code != "E1034")
					throw 'unexpected ${diagnostic.format()}';
			return error.diagnostics;
		}
		return [];
	}

	static function expect(errors:Array<Diagnostic>, prefixes:Array<String>):Void {
		var messages = [for (error in errors) error.message];
		var matches = messages.length == prefixes.length;
		for (index in 0...prefixes.length)
			if (matches && messages[index].indexOf(prefixes[index]) != 0)
				matches = false;
		if (!matches)
			throw 'expected\n${prefixes.join("\n")}\ngot\n${messages.join("\n")}';
	}
}
