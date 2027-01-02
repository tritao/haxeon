import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * ADR 0029 decision 8: a `@:scoped` span parameter is borrowed only for the call. A body may read it, slice it, copy it, bind
 * it and its slices to locals, compare it, pass it to another `@:scoped` parameter, and capture it in a lambda that is only
 * borrowed; E1036 names each use that could keep it past the call (returned, stored, thrown, assigned to an enclosing
 * function's variable, converted, a method's receiver, passed where it may be kept, captured by a closure that may outlive the
 * call), following it through locals and slices. A lambda written for a `@:scoped` callback borrows its span the same way, so
 * `NativeSpan.borrow` lends a span that cannot outlive the callback. The mark is part of the function type: a function that may
 * keep its span does not stand for one that borrows it, and an override or implementation may add the mark but not drop it.
 * Only a span can be marked. An FFI function's `_span` companion takes its spans `@:scoped`.
 */
class ScopedSpansMain {
	static final PRELUDE = [
		"import runtime.memory.NativeArena;",
		"import runtime.memory.NativeSpan;",
		"import runtime.memory.RawPtr;",
		"import runtime.memory.Span;",
		"class Holder {",
		"  public var kept:Null<Span<Int32>> = null;",
		"  public static var shared:Null<Span<Int32>> = null;",
		"  public function new() {}",
		"}",
		"class Counted extends Span<Int32> {",
		"  public var reads = 0;",
		"  public unsafe function new(base:RawPtr<Int32>, length:Int) super(base, length, RawPtr.nullPtr());",
		"  public function read(index:Int):Int { reads++; return get(index); }",
		"}",
		"function keep(span:Span<Int32>):Int return span.length;",
		"function sum(@:scoped span:Span<Int32>):Int {",
		"  var total = 0;",
		"  for (index in 0...span.length) total += span.get(index);",
		"  return total;",
		"}",
		"function lend(body:(@:scoped span:Span<Int32>) -> Int):Int {",
		"  var arena = new NativeArena(64);",
		"  var ints:RawPtr<Int32> = arena.alloc(4);",
		"  var span = unsafe { for (index in 0...4) ints.offset(index).store(index + 1); new Span<Int32>(ints, 4, RawPtr.nullPtr()); };",
		"  var result = body(span);",
		"  arena.dispose();",
		"  return result;",
		"}",
	].join("\n");

	/** Uses that keep nothing, each a function whose result `main` adds up. */
	static final BORROWS = [
		"function reads(@:scoped span:Span<Int32>):Int return span.get(0) + span.length + unsafe { span.at(1).load() };",
		"function copies(@:scoped span:Span<Int32>):Int return span.toArray().length;",
		"function slices(@:scoped span:Span<Int32>):Int {",
		"  var tail = span.slice(1, span.length - 1);",
		"  var last = tail.slice(tail.length - 1, 1);",
		"  return sum(tail) + last.get(0) + sum(span.slice(0, 2));",
		"}",
		"function relays(@:scoped span:Span<Int32>):Int return sum(span) + reads(span);",
		"function chooses(@:scoped span:Span<Int32>, @:scoped other:Span<Int32>, first:Bool):Int {",
		"  var picked = first ? span : other;",
		"  return picked == span ? sum(picked) : 0;",
		"}",
		"function rebinds(@:scoped span:Span<Int32>):Int {",
		"  var current = span;",
		"  var total = 0;",
		"  while (current.length > 0) {",
		"    total += current.get(0);",
		"    current = current.slice(1, current.length - 1);",
		"  }",
		"  return total;",
		"}",
		"function checks(@:scoped span:Null<Span<Int32>>):Int return span == null ? 0 : span.length;",
		"function inBorrowedLambda(@:scoped span:Span<Int32>):Int {",
		"  var values = [1, 2, 3];",
		"  var found = values.filter(value -> span.get(value) > 2);",
		"  return found.length + lend(other -> sum(other) + sum(span));",
		"}",
		"function nested():Int return lend(outer -> lend(inner -> sum(outer) * sum(inner)));",
		"function borrows():Int {",
		"  var arena = new NativeArena(64);",
		"  var ints:RawPtr<Int32> = arena.alloc(3);",
		"  var native = unsafe { for (index in 0...3) ints.offset(index).store(index * 10); new NativeSpan<Int32>(ints, 3); };",
		"  var total = native.borrow(span -> sum(span.slice(1, 2)));",
		"  native.borrow(span -> {",
		"    total += span.get(2);",
		"  });",
		"  arena.dispose();",
		"  return total;",
		"}",
		"function callback(@:scoped span:Span<Int32>):Int return span.length;",
		"function asValue():Int return lend(callback);",
		"function widens():Int {",
		"  var any:(span:Span<Int32>) -> Int = callback;",
		"  return any(unsafe { new Span<Int32>(RawPtr.nullPtr(), 0, RawPtr.nullPtr()) });",
		"}",
	].join("\n");

	static final MAIN = [
		"function main():Int {",
		"  var one = lend(reads) + lend(copies) + lend(slices) + lend(relays) + lend(rebinds) + lend(checks);",
		"  var two = lend(span -> chooses(span, span.slice(0, 1), true)) + lend(inBorrowedLambda);",
		"  return one + two + nested() + borrows() + asValue() + widens();",
		"}",
	].join("\n");

	static function main():Void {
		// reads 1 + 4 + 2, copies 4, slices 9 + 4 + 3, relays 10 + 7, rebinds 10, checks 4; chooses 10, inBorrowedLambda
		// 2 + 10 + 10; nested 100; borrows 30 + 20; asValue 4; widens 0.
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [PRELUDE, BORROWS, MAIN].join("\n"));
		var exit = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (exit != 7 + 4 + 16 + 17 + 10 + 4 + 10 + 22 + 100 + 50 + 4)
			throw 'the borrowing program computed $exit';

		reject("function returns(@:scoped span:Span<Int32>):Span<Int32> return span;", "is returned");
		reject("function returnsSlice(@:scoped span:Span<Int32>):Span<Int32> return span.slice(0, 1);", "is returned");
		reject("function viaLocal(@:scoped span:Span<Int32>):Span<Int32> { var alias = span; return alias; }",
			"is returned");
		reject("function later(@:scoped span:Span<Int32>):Null<Span<Int32>> {"
			+ " var alias:Null<Span<Int32>> = null; alias = span.slice(0, 1); return alias; }", "is returned");
		reject("function either(@:scoped span:Span<Int32>, other:Span<Int32>, first:Bool):Span<Int32>"
			+ " return first ? other : span;", "is returned");
		reject("function field(@:scoped span:Span<Int32>, holder:Holder):Void holder.kept = span;", "is stored");
		reject("function global(@:scoped span:Span<Int32>):Void Holder.shared = span.slice(0, 1);", "is stored");
		reject("function array(@:scoped span:Span<Int32>):Array<Span<Int32>> return [span];", "is stored");
		reject("function push(@:scoped span:Span<Int32>, all:Array<Span<Int32>>):Void all.push(span);", "is stored");
		reject("function map(@:scoped span:Span<Int32>, all:Map<Int, Span<Int32>>):Void all[0] = span;", "is stored");
		reject("function throws(@:scoped span:Span<Int32>):Void throw span;", "is thrown");
		reject("function dynamic(@:scoped span:Span<Int32>):Dynamic return span;", "converted to Dynamic");
		reject("function converts(@:scoped span:Span<Int32>):Int { var value:Dynamic = span; return 0; }",
			"converted to Dynamic");
		reject("function passes(@:scoped span:Span<Int32>):Int return keep(span);",
			"is passed to a parameter that may keep it");
		reject("function receiver(@:scoped span:Counted):Int return span.read(0);",
			"is the receiver of a method that may keep it");
		reject("function captures(@:scoped span:Span<Int32>):() -> Int return () -> span.length;",
			"is captured by a closure that may outlive the call");
		reject("function stores(@:scoped span:Span<Int32>):Int { var read = () -> span.length; return read(); }",
			"is captured by a closure that may outlive the call");
		reject("function forwards(@:scoped span:Span<Int32>):Int return lend(other -> keep(span));",
			"is captured by a closure where it is passed to a parameter that may keep it");
		// A lambda written for a @:scoped callback borrows its span: it cannot hand it out.
		reject("function leaks():Int { var kept:Null<Span<Int32>> = null; lend(span -> { kept = span; return 0; });"
			+ " return kept == null ? 0 : kept.length; }", "is assigned to a variable of an enclosing function");
		reject("function escapes():Int return lend(span -> keep(span));", "is passed to a parameter that may keep it");
		reject("function borrowed():Span<Int32> { var none:RawPtr<Int32> = RawPtr.nullPtr();"
			+ " var native = unsafe { new NativeSpan<Int32>(none, 0) };"
			+ " return native.borrow(span -> span); }", "is returned");
		// One error names every parameter a body keeps.
		var errors =
			errorsOf("function both(@:scoped first:Span<Int32>, @:scoped second:Span<Int32>, holder:Holder):Void {"
			+ " holder.kept = first; Holder.shared = second; }");
		if (errors.length != 2 || !errors[0].message.contains('"first" is stored')
			|| !errors[1].message.contains('"second" is stored'))
			throw 'expected an error for each parameter, got ${[for (error in errors) error.message]}';

		// Only a span can be borrowed for the call.
		rejectCode("function marked(@:scoped count:Int):Int return count;", "E1036", "only a Span parameter");
		rejectCode("function lambda():Int { var run = function(@:scoped count:Int):Int return count; return run(1); }",
			"E1036",
			"only a Span parameter");

		// The mark is part of the type: a function that may keep its span does not stand for one that borrows it.
		rejectCode("function narrows():Int return lend(keep);", "E1009", "expected (@:scoped");
		rejectCode("function narrowsValue():Void { var f:(@:scoped span:Span<Int32>) -> Int = keep; }", "E1002");
		// An override or implementation may add the mark, not drop it.
		var base = "class Base { public function new() {} public function read(@:scoped span:Span<Int32>):Int return 0;"
			+ " public function take(span:Span<Int32>):Int return 0; }";
		rejectCode(base + " class Child extends Base { override public function read(span:Span<Int32>):Int return 0; }",
			"E1020", "borrows only for the call");
		accept(base
			+ " class Child extends Base { override public function take(@:scoped span:Span<Int32>):Int return 0; }");
		var contract = "interface Reader { function read(@:scoped span:Span<Int32>):Int; }";
		rejectCode(contract + " class Impl implements Reader { public function new() {}"
			+ " public function read(span:Span<Int32>):Int return 0; }", "E1003", "borrows only for the call");
		accept(contract + " class Impl implements Reader { public function new() {}"
			+ " public function read(@:scoped span:Span<Int32>):Int return span.length; }");

		// An FFI function's `_span` companion borrows its spans for the call: a borrowed span or a scoped parameter goes
		// straight to native code, and a companion's span is as scoped inside it as any other.
		var ffi = new Compiler("stdlib");
		ffi.addFfiInterface("sums.hxi", 'interface Sums @target("x86_64-linux-gnu") @library("sums") {\n'
			+ '\textern fn total(values: ptr<const<i32>> @in_array("count"), count: u32) -> i32 @symbol("sums_total");\n'
			+ '}');
		ffi.update("Main.hx", "import Sums;\n" + PRELUDE + "\n"
			+ "function relay(@:scoped span:Span<Int32>):Int return Sums.total_span(span.slice(1, span.length - 1));\n"
			+ "function main():Int {\n"
			+ "  var none:RawPtr<Int32> = RawPtr.nullPtr();\n"
			+ "  return unsafe { new NativeSpan<Int32>(none, 0) }.borrow(span -> Sums.total_span(span) + relay(span)) + lend(relay);\n"
			+ "}");
		ffi.compile("Main");

		// A caller depends on the callee's mark: unmarking `sum` makes `relays`, which passes it its span, fail.
		var incremental = new Compiler("stdlib");
		incremental.update("Main.hx", [PRELUDE, BORROWS, MAIN].join("\n"));
		incremental.compile("Main");
		incremental.update("Main.hx",
			[PRELUDE.split("function sum(@:scoped span").join("function sum(span"), BORROWS, MAIN].join("\n"));
		var unmarked = compileErrors(incremental);
		if (unmarked.length == 0 || unmarked[0].code != "E1036")
			throw 'unmarking a callee did not fail its callers: ${[for (error in unmarked) error.format()]}';
		println("PASS: E1036 names each use that could keep a @:scoped span past the call, and the mark is part of the function type");
	}

	static function source(declarations:String):String
		return PRELUDE + "\n" + declarations + "\nfunction main():Int return 0;";

	static function accept(declarations:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source(declarations));
		compiler.compile("Main");
	}

	/** Fails unless `declarations` are rejected with E1036 whose message holds `fragment`. */
	static function reject(declarations:String, fragment:String):Void
		rejectCode(declarations, "E1036", fragment);

	static function rejectCode(declarations:String, code:String, ?fragment:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source(declarations));
		try
			compiler.compile("Main")
		catch (error:CompileError) {
			if (error.diagnostic.code != code || fragment != null && !error.diagnostic.message.contains(fragment))
				throw 'expected $code${fragment == null ? "" : ' "$fragment"'} for $declarations, got ${error.diagnostic.format()}';
			return;
		}
		throw 'accepted: $declarations';
	}

	static function errorsOf(declarations:String):Array<Diagnostic> {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source(declarations));
		return compileErrors(compiler);
	}

	static function compileErrors(compiler:Compiler):Array<Diagnostic> {
		try
			compiler.compile("Main")
		catch (error:CompileError)
			return error.diagnostics;
		return [];
	}
}
