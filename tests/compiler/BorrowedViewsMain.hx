import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * docs/design/BORROWED_VIEWS.md, phase 1: a value of a `@:borrowedView` type reads memory another value owns, so it lives in
 * locals, arguments and results. E1037 names each use that could keep it longer: a field, a global, an array, a map, a
 * structure, an enum case, a type argument, `Dynamic`, an interface, a throw, a closure that is not only borrowed, and a return
 * or an assignment past the `scoped` binding it was made from. A type without the mark is untouched.
 */
class BorrowedViewsMain {
	static final PRELUDE = [
		"import std.bytes.Bytes;",
		"class Memory implements Disposable {",
		"  public final bytes:Bytes = Bytes.alloc(16);",
		"  public function new() for (index in 0...16) bytes.set(index, index);",
		"  public function view():View return new View(bytes, 0, 16);",
		"  public function dispose():Void {}",
		"}",
		"interface Sized { function size():Int; }",
		"@:borrowedView",
		"struct View {",
		"  final bytes:Bytes;",
		"  final start:Int;",
		"  public final length:Int;",
		"  public function new(bytes:Bytes, start:Int, length:Int) {",
		"    this.bytes = bytes; this.start = start; this.length = length;",
		"  }",
		"  public function get(index:Int):Int return bytes.get(start + index);",
		"  public function slice(from:Int, count:Int):View return new View(bytes, start + from, count);",
		"}",
		"function sum(view:View):Int {",
		"  var total = 0;",
		"  for (index in 0...view.length) total += view.get(index);",
		"  return total;",
		"}",
		"function keep(@:escaping action:() -> Int):() -> Int return action;",
		"function apply(action:() -> Int):Int return action();",
		"function same<T>(value:T):T return value;",
	].join("\n");

	/** Uses that keep nothing, each a function whose result `main` adds up. */
	static final BORROWS = [
		"function middle(view:View):View return view.slice(4, 4);",
		"function locals():Int {",
		"  scoped var memory = new Memory();",
		"  var all = memory.view();",
		"  var part = all.slice(1, 3);",
		"  part = middle(all);",
		"  return sum(part) + all.get(15);",
		"}",
		"function chooses(view:View, first:Bool):View {",
		"  var picked = first ? view.slice(0, 2) : view;",
		"  return picked;",
		"}",
		"function nullable(view:Null<View>):Int return view == null ? 0 : view.length;",
		"function rebinds(view:View):Int {",
		"  var rest = view, total = 0;",
		"  while (rest.length > 0) { total += rest.get(0); rest = rest.slice(1, rest.length - 1); }",
		"  return total;",
		"}",
		"function lends(view:View):Int return apply(() -> view.get(3)) + [1, 2].filter(value -> view.get(value) > 1).length;",
		"function inner(memory:Memory):View {",
		"  var kept = memory.view();",
		"  { scoped var other = new Memory(); var short = other.view(); kept = kept.slice(short.get(1), 2); }",
		"  return kept;",
		"}",
		"function callback(read:(View) -> Int):Int { scoped var memory = new Memory(); return read(memory.view()); }",
		"@:borrowedView struct Pair { public final first:View; public final second:View;",
		"  public function new(first:View, second:View) { this.first = first; this.second = second; } }",
		"function pairs(view:View):Int { var pair = new Pair(view, view.slice(1, 1)); return pair.first.length + pair.second.get(0); }",
	].join("\n");

	static final MAIN = [
		"function main():Int {",
		"  var memory = new Memory(), view = memory.view();",
		"  return locals() + chooses(view, true).length + nullable(view) + nullable(null) + rebinds(view)",
		"    + lends(view) + inner(memory).get(0) + callback(sum) + callback(other -> other.length) + pairs(view);",
		"}",
	].join("\n");

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [PRELUDE, BORROWS, MAIN].join("\n"));
		// locals 4+5+6+7 + 15; chooses 2; nullable 16; rebinds 120; lends 3 + 1; inner 1; callback 120 + 16; pairs 16 + 1.
		var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		// An exit code has eight bits.
		if (exit != (37 + 2 + 16 + 120 + 4 + 1 + 120 + 16 + 17) % 256)
			throw 'the borrowing program computed $exit';

		// Declarations.
		reject("class Holder { var kept:View; public function new(view:View) kept = view; }", "stored in field");
		reject("class Holder { var kept:Null<View> = null; public function new() {} }", "stored in field");
		reject("class Holder { static var shared:Null<View> = null; }", "stored in field");
		reject("class Holder { var all:Array<View> = []; public function new() {} }", "stored in field");
		reject("struct Plain { final view:View; public function new(view:View) this.view = view; }", "stored in field");
		reject("@:borrowedView struct Many { final views:Array<View>; public function new() views = []; }",
			"stored in field");
		reject("var shared:Null<View> = null;", "stored in field");
		reject("enum Held { Some(view:View); None; }", "stored in enum case");
		reject("function takes(all:Array<View>):Int return all.length;", "held by an argument");
		reject("function gives():Map<Int, View> return [];", "held by the result");

		// Bodies.
		reject("function array(view:View):Int { var all = [view]; return all.length; }", "stored in a container");
		reject("function grows(view:View):Int { var all:Array<View> = []; all.push(view); return all.length; }",
			"stored in a container");
		reject("function map(view:View):Int { var all = [1 => view]; return 0; }", "stored in a container");
		reject("function structure(view:View):Int { var held = {view: view}; return 0; }", "stored in a container");
		reject("function dynamic(view:View):Dynamic return view;", "converted to Dynamic");
		reject("function converts(view:View):Int { var value:Dynamic = view; return 0; }", "converted to Dynamic");
		reject("function throws(view:View):Int { throw view; }", "is thrown");
		reject("function generic(view:View):Int return same(view).length;", "is a type argument");
		reject("enum Maybe<T> { One(value:T); None; } function some(view:View):Int { var held = Maybe.One(view); return 0; }",
			"stored in a container");

		// Closures.
		reject("function escapes(view:View):() -> Int return () -> view.length;", "captured by a closure");
		reject("function kept(view:View):Int return keep(() -> view.length)();", "captured by a closure");
		reject("function nested(view:View):Int return apply(() -> keep(() -> view.length)());",
			"captured by a closure");
		reject("function inside():Int return apply(() -> { var all = [new Memory().view()]; return all.length; });",
			"stored in a container");

		// Scoped owners.
		reject("function past():View { scoped var memory = new Memory(); return memory.view(); }",
			'returned past the scoped binding "memory"');
		reject("function sliced():View { scoped var memory = new Memory(); return memory.view().slice(1, 2); }",
			"returned past");
		reject("function local():View { scoped var memory = new Memory(); var view = memory.view();"
			+ " var part = view.slice(1, 2); return part; }", "returned past");
		reject("function relayed():View { scoped var memory = new Memory(); return middle(memory.view()); }"
			+ " function middle(view:View):View return view.slice(1, 1);", "returned past");
		reject("function outlives():Int { var view = new Memory().view();"
			+ " { scoped var memory = new Memory(); view = memory.view(); } return view.length; }",
			"assigned to a variable that outlives");
		reject("function argument(view:View):Int { { scoped var memory = new Memory(); view = memory.view(); }"
			+ " return view.length; }", "assigned to a variable that outlives");

		// The library's view.
		reject("function mapped(path:String):Null<std.fs.MappedFile.MappedView> {"
			+ " scoped var file = std.fs.MappedFile.openRead(path).unwrap(); return file.view(); }", "returned past");

		// Without the mark the same type may be kept, and marking it fails who keeps it.
		var keeping = "class Holder { var kept:View; public function new(view:View) kept = view; }\n"
			+ "function all(view:View):Int return [view].length;";
		var incremental = new Compiler("stdlib");
		incremental.update("Main.hx", source(keeping).split("@:borrowedView\n").join(""));
		incremental.compile("Main");
		incremental.update("Main.hx", source(keeping));
		if (!failsWithEscape(incremental))
			throw "marking a type did not fail the class that keeps it";
		for (body in [
			"function all(view:View):Int return [view].length;",
			"function caught(view:View):() -> Int return () -> view.length;"
		]) {
			var split = new Compiler("stdlib"), views = PRELUDE;
			split.update("Views.hx", views.split("@:borrowedView\n").join(""));
			split.update("Main.hx", 'import Views;\n$body\nfunction main():Int return 0;');
			split.compile("Main");
			split.update("Views.hx", views);
			if (!failsWithEscape(split))
				throw 'marking a type did not fail another module: $body';
			split.update("Views.hx", views.split("@:borrowedView\n").join(""));
			split.compile("Main");
		}
		if (wrong.length > 0)
			throw wrong.join("\n");
		Sys.println("PASS: E1037 names each use that could keep a @:borrowedView value past the memory it reads");
	}

	static function source(declarations:String):String
		return PRELUDE + "\n" + declarations + "\nfunction main():Int return 0;";

	static function failsWithEscape(compiler:Compiler):Bool {
		try
			compiler.compile("Main")
		catch (error:CompileError)
			return error.diagnostic.code == "E1037";
		return false;
	}

	/** What `reject` found wrong, all of it reported at once. */
	static final wrong:Array<String> = [];

	/** Expects `declarations` to be rejected with E1037 in `Main.hx`, with `fragment` in the message. */
	static function reject(declarations:String, fragment:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source(declarations));
		try
			compiler.compile("Main")
		catch (error:CompileError) {
			var found = error.diagnostic;
			if (found.code != "E1037" || found.message.indexOf(fragment) < 0 || found.span.file.path != "Main.hx")
				wrong.push('expected E1037 "$fragment" for $declarations, got ${found.format()}');
			return;
		}
		wrong.push('accepted: $declarations');
	}
}
