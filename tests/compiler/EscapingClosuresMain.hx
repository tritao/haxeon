import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * ADR 0015: a function-typed parameter does not outlive the call unless it is marked `@:escaping`. E1034 names each one a body
 * keeps (stored, returned, captured by a closure that may outlive the call, passed to a parameter that keeps it) at the use
 * that keeps it, with a fix that marks the parameter. Calling it, comparing it with null, passing it to a parameter that does
 * not keep it (`sort` and `exists` included), and capturing it in a lambda or local function that is only called keep nothing.
 * The mark is part of the function type: a function that keeps its argument is not one that promises not to, and an override
 * or interface implementation may drop the mark but not add it. A caller depends on the callee's mark, so marking a callee
 * makes a caller that forwards to it fail.
 */
class EscapingClosuresMain {
	static final keeps = [
		"class Holder {",
		"  var kept:Null<() -> Int> = null;",
		"  public function new() {}",
		"  public function hold(make:() -> Int):Void kept = make;",
		"}",
		"function returns(run:() -> Int):() -> Int return run;",
		"function captures(run:() -> Int):() -> Int return () -> run() + 1;",
		"function store(@:escaping run:() -> Int):Void {}",
		"function forwards(run:() -> Int):Void store(run);"
	];

	static final borrows = [
		"function calls(run:() -> Int):Int return run() + run();",
		"function checks(run:Null<() -> Int>):Int return run == null ? 0 : run();",
		"function relays(run:() -> Int):Int return calls(run);",
		"function sorts(values:Array<Int>, order:Int->Int->Int):Void values.sort((a, b) -> order(a, b));",
		"function finds(values:Array<Int>, test:Int->Bool):Bool return values.exists(value -> test(value));",
		"function inLambda(run:() -> Int):Int return calls(() -> run() * 2);",
		"function recurses(arm:Int->Void):Void {",
		"  function branch(low:Int, high:Int):Void {",
		"    if (low >= high) return;",
		"    arm(low);",
		"    branch(low + 1, high);",
		"  }",
		"  branch(0, 3);",
		"}"
	];

	static final uses = [
		"function main():Int {",
		"  var one = () -> 1;",
		"  new Holder().hold(one);",
		"  forwards(one);",
		"  var values = [3, 1, 2];",
		"  sorts(values, (a, b) -> a - b);",
		"  var total = 0;",
		"  recurses(value -> total += value);",
		"  return returns(one)() + captures(one)() + checks(one) + relays(one) + inLambda(one) + total",
		"    + (finds(values, value -> value == 2) ? 1 : 0);",
		"}"
	];

	static function main():Void {
		var compiler = new Compiler("stdlib");
		var source = keeps.concat(borrows).concat(uses).join("\n");
		compiler.update("Main.hx", source);
		var errors = compile(compiler);
		expect(errors, [
			'Closure parameter "make" is stored',
			'Closure parameter "run" is returned',
			'Closure parameter "run" is captured by a closure that may outlive the call',
			'Closure parameter "run" is passed to a parameter that may keep it'
		]);
		// Each fix marks its parameter, where the parameter's name starts.
		for (error in errors) {
			var edits = error.fixes == null || error.fixes.length != 1 ? [] : error.fixes[0].edits;
			if (edits.length != 1 || edits[0].replacement != "@:escaping " || edits[0].span.start != edits[0].span.end)
				throw 'the fix of "${error.message}" does not insert @:escaping';
			var marked = TextOffsets.slice(source, edits[0].span.start, edits[0].span.start + 4);
			if (marked != "make" && marked != "run:")
				throw 'the fix of "${error.message}" is not at its parameter: "$marked"';
		}

		// Marked, nothing fails; the program runs.
		var fixed = source.split("hold(make:").join("hold(@:escaping make:")
			.split("returns(run:").join("returns(@:escaping run:")
			.split("captures(run:").join("captures(@:escaping run:")
			.split("forwards(run:").join("forwards(@:escaping run:");
		compiler.update("Main.hx", fixed);
		expect(compile(compiler), []);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 1 + 2 + 1 + 2 + 4 + 3 + 1)
			throw "the marked program computed the wrong value";

		// A caller depends on the mark of what it calls: marking `calls` makes `relays`, which forwards to it, keep its argument.
		compiler.update("Main.hx", fixed.split("function calls(run:").join("function calls(@:escaping run:"));
		expect(compile(compiler), [
			'Closure parameter "run" is passed to a parameter that may keep it',
			'Closure parameter "run" is captured by a closure that may outlive the call'
		]);

		// The mark is part of the type: a function that keeps its argument does not stand for one that promises not to.
		reject("var narrow:(() -> Int) -> Void = store;", "E1002");
		accept("var wide:(@:escaping run:() -> Int) -> Void = (run:() -> Int) -> {};");

		// An override or implementation may drop the mark, not add it.
		var base = "class Base { public function new() {} public function visit(each:Int->Void):Void each(1);"
			+ " public function store(@:escaping each:Int->Void):Void {} }";
		reject(base + " class Child extends Base { override public function visit(@:escaping each:Int->Void):Void {} }",
			"E1020", "inherited");
		accept(base + " class Child extends Base { override public function store(each:Int->Void):Void each(2); }");
		var contract =
			"interface Runner { function run(task:() -> Void):Void; function keep(@:escaping task:() -> Void):Void; }";
		reject(contract + " class Impl implements Runner { public function new() {}"
			+ " public function run(@:escaping task:() -> Void):Void {} public function keep(task:() -> Void):Void task(); }",
			"E1003", "interface");
		accept(contract + " class Impl implements Runner { public function new() {}"
			+ " public function run(task:() -> Void):Void task(); public function keep(task:() -> Void):Void task(); }");
		// A constructor keeps what it is given. Called, its argument is kept; taken as a function value, it is a function that
		// keeps its argument, which a function type promising not to does not stand for.
		var holder = "enum Holder { Handler(f:() -> Int); }";
		reject(holder + " function hold(run:() -> Int):Holder return Handler(run);", "E1034", "\"run\"");
		accept(holder + " function hold(@:escaping run:() -> Int):Holder return Handler(run);");
		accept(holder + " function make():Holder { var handler = Holder.Handler; return handler(() -> 1); }");
		reject(holder + " function make(run:() -> Int):Holder { var handler = Holder.Handler; return handler(run); }",
			"E1034", "\"run\"");
		reject(holder + " function apply(make:(f:() -> Int) -> Holder):Holder return make(() -> 1);"
			+ " function use():Holder return apply(Holder.Handler);", "E1009", "@:escaping");
		accept(holder + " function apply(make:(@:escaping f:() -> Int) -> Holder):Holder return make(() -> 1);"
			+ " function use():Holder return apply(Holder.Handler);");
		var record = "struct Record { public var run:() -> Int; }";
		reject(record + " function hold(run:() -> Int):Record return new Record(run);", "E1034", "\"run\"");
		reject(record + " function hold(run:() -> Int):Record return new Record(run: run);", "E1034", "\"run\"");
		reject(record + " function swap(record:Record, run:() -> Int):Record return record.with(run: run);", "E1034",
			"\"run\"");
		accept(record + " function hold(@:escaping run:() -> Int):Record return new Record(run);");
		// Marks inside a function-typed argument compare the other way round from those of the argument itself. A callback that
		// promises not to keep its own argument stands for one that may, so a function taking callbacks that may keep theirs
		// stands for one taking callbacks that do not: a lambda, an override and an implementation may add the mark there, and
		// not drop it. A result compares as a value does: an override may return a function that keeps less.
		var keeps = "(cb:(@:escaping next:() -> Void) -> Void)", borrows = "(cb:(next:() -> Void) -> Void)";
		accept('var a:${borrows} -> Void = ${keeps} -> {};');
		reject('var a:${keeps} -> Void = ${borrows} -> {};', "E1003");
		accept('function take${keeps}:Void {} function give(next:() -> Void):Void next(); function use():Void take(give);');
		var base = (callback:String,
			result:String) -> 'class Base { public function new() {} public function visit${callback}:Void {}'
			+ ' public function make():${result} return null; }';
		accept(base(borrows, "Null<(next:() -> Void) -> Void>")
			+ ' class Child extends Base { override public function visit${keeps}:Void {} }');
		reject(base(keeps, "Null<(next:() -> Void) -> Void>")
			+ ' class Child extends Base { override public function visit${borrows}:Void {} }', "E1020", "inherited");
		accept(base(keeps, "Null<(@:escaping next:() -> Void) -> Void>")
			+ ' class Child extends Base { override public function make():Null<(next:() -> Void) -> Void> return null; }');
		reject(base(keeps, "Null<(next:() -> Void) -> Void>")
			+ ' class Child extends Base { override public function make():Null<(@:escaping next:() -> Void) -> Void>'
			+ ' return null; }', "E1020", "inherited");
		var runner = (callback:String) -> 'interface Runner { function run${callback}:Void; }';
		accept(runner(borrows)
			+ ' class Impl implements Runner { public function new() {} public function run${keeps}:Void {} }');
		reject(runner(keeps)
			+ ' class Impl implements Runner { public function new() {} public function run${borrows}:Void {} }',
			"E1003", "interface");
		// Inside any other type the marks compare exactly: an array of callbacks is read and written.
		reject("class Base { public function new() {} public function all(cbs:Array<(@:escaping next:() -> Void) -> Void>):Void {} }"
			+ " class Child extends Base { override public function all(cbs:Array<(next:() -> Void) -> Void>):Void {} }",
			"E1020",
			"inherited");
		Sys.println("PASS: E1034 names each closure parameter a body keeps, with a fix, and @:escaping is part of the function type");
	}

	static function accept(declarations:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			declarations + "\nfunction store(@:escaping run:() -> Int):Void {}\nfunction main():Int return 0;");
		compiler.compile("Main");
	}

	static function reject(declarations:String, code:String, ?fragment:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			declarations + "\nfunction store(@:escaping run:() -> Int):Void {}\nfunction main():Int return 0;");
		try
			compiler.compile("Main")
		catch (error:CompileError) {
			if (error.diagnostic.code != code || fragment != null && !error.diagnostic.message.contains(fragment))
				throw 'expected $code, got ${error.diagnostic.format()}';
			return;
		}
		throw 'accepted: $declarations';
	}

	/** The E1034 errors of compiling `Main`, or none when it compiles. */
	static function compile(compiler:Compiler):Array<Diagnostic> {
		try
			compiler.compile("Main")
		catch (error:CompileError)
			return [for (diagnostic in error.diagnostics) if (diagnostic.code == "E1034") diagnostic];
		return [];
	}

	static function expect(errors:Array<Diagnostic>, prefixes:Array<String>):Void {
		var messages = [for (error in errors) error.message];
		var matches = messages.length == prefixes.length;
		for (index in 0...prefixes.length)
			if (matches && !messages[index].startsWith(prefixes[index]))
				matches = false;
		if (!matches)
			throw 'expected\n${prefixes.join("\n")}\ngot\n${messages.join("\n")}';
	}
}
