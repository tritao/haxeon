import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;

/**
 * Compiler diagnostics for stackless `async` / `await` (ADR 0045, Stage 2).
 */
class AsyncAwaitMain {
	static function main():Void {
		expectError("await outside async function",
			"import std.async.Future; function f(fut:Future<Int>):Int { return await fut; }",
			"`await` can only be used inside an `async` function");

		expectError("await inside non-async lambda inside async function",
			"import std.async.Future; async function f(fut:Future<Int>):Future<Int> { var g = () -> await fut; return g(); }",
			"`await` can only be used inside an `async` function");

		expectError("await on non-Future value",
			"import std.async.Future; async function f():Future<Int> { var x = await 42; return x; }",
			"`await` expects `std.async.Future<T>`");

		expectError("async function with non-Future return type",
			"async function f():Int { return 42; }",
			"An `async` function must return `std.async.Future<T>`");

		// Valid async function compiles cleanly.
		Frontend.compile("import std.async.Future; import std.async.Promise; "
			+ "async function ok():Future<Int> { var p = new Promise<Int>(); p.complete(42); return await p.future; } "
			+ "function main():Int { ok(); return 0; }");

		Sys.println("PASS: async/await typing and diagnostics");
	}

	static function expectError(label:String, source:String, expectedMessage:String):Void {
		try {
			Frontend.compile(source + " function main():Int return 0;");
		} catch (error:CompileError) {
			if (error.diagnostic.message.indexOf(expectedMessage) < 0)
				throw 'Expected "$expectedMessage" for $label, got: ${error.diagnostic.message}';
			return;
		}
		throw 'Expected compile error for $label';
	}
}
