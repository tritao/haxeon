import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;

/**
 * Compiler diagnostics and lowering coverage for stackless `async` / `await` (ADR 0045, Stage 2 + Stage 3).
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

		expectError("scoped var on non-Disposable inside async function",
			"import std.async.Future; import std.async.Promise; "
			+ "class Plain { public function new() {} } "
			+ "async function f():Future<Int> { scoped var x = new Plain(); var p = new Promise<Int>(); p.complete(1); return await p.future; }",
			"Disposable");

		expectError("try await on non-Result Future",
			"import std.async.Future; import std.async.Promise; "
			+ "async function f():Future<Result<Int, String>> { var p = new Promise<Int>(); p.complete(1); var x = try await p.future; return Ok(x); }",
			"Result");

		expectError("try await with incompatible async return type",
			"import std.async.Future; import std.async.Promise; "
			+ "async function f():Future<Int> { var p = new Promise<Result<Int, String>>(); p.complete(Ok(1)); var x = try await p.future; return x; }",
			"Result");

		// Valid async function compiles cleanly.
		Frontend.compile("import std.async.Future; import std.async.Promise; "
			+ "async function ok():Future<Int> { var p = new Promise<Int>(); p.complete(42); return await p.future; } "
			+ "function main():Int { ok(); return 0; }");

		// Valid Stage 3 features: try/catch across await, defer/scoped var across await, try await Result,
		// recursive local async function, switch with await, and loops with break/continue.
		Frontend.compile("import std.async.Future; import std.async.Promise; "
			+ "class Res implements Disposable { public function new() {} public function dispose():Void {} } "
			+ "function doneInt(v:Int):Future<Int> { var p = new Promise<Int>(); p.complete(v); return p.future; } "
			+ "function doneRes(v:Int):Future<Result<Int, String>> { var p = new Promise<Result<Int, String>>(); p.complete(Ok(v)); return p.future; } "
			+ "function doneVoidRes():Future<Result<Void, String>> { var p = new Promise<Result<Void, String>>(); p.complete(Ok()); return p.future; } "
			+ "async function stage3():Future<Result<Int, String>> { "
			+ "  scoped var r = new Res(); "
			+ "  var acc = 0; "
			+ "  defer acc += 1; "
			+ "  try { "
			+ "    try await doneVoidRes(); "
			+ "    acc += try await doneRes(10); "
			+ "    for (i in 0...3) { "
			+ "      defer acc += 0; "
			+ "      if (i == 1) continue; "
			+ "      acc += await doneInt(i); "
			+ "      if (i == 2) break; "
			+ "    } "
			+ "  } catch (e:Exception) { "
			+ "    acc += await doneInt(1); "
			+ "    throw e; "
			+ "  } "
			+ "  async function rec(n:Int):Future<Int> { if (n <= 0) return 0; return n + await rec(n - 1); } "
			+ "  var s = await rec(3); "
			+ "  final opt:Result<Int, String> = Ok(s); "
			+ "  switch opt { case Ok(v): acc += await doneInt(v); case Err(_): } "
			+ "  return Ok(acc); "
			+ "} "
			+ "function main():Int { stage3(); return 0; }");

		// Valid Stage 4 features: 0-await synchronous fast-path, Future.resolved/cancelled/stopped, AsyncScope.spawn.
		Frontend.compile("import std.async.AsyncScope; import std.async.Future; "
			+ "class Res implements Disposable { public function new() {} public function dispose():Void {} } "
			+ "function syncRes(v:Int):Result<Int, String> return Ok(v); "
			+ "async function zeroAwaitVal(x:Int):Future<Int> { return x + 1; } "
			+ "async function zeroAwaitVoid():Future<Void> { scoped var r = new Res(); defer {} } "
			+ "async function zeroAwaitInferred(x:Int) { return x * 2; } "
			+ "async function zeroAwaitResult(x:Int):Future<Result<Int, String>> { var v = try syncRes(x); return Ok(v); } "
			+ "async function fastAwait():Future<Int> { await Future.resolvedVoid(); return await Future.resolved(42); } "
			+ "function main():Int { "
			+ "  final s = new AsyncScope(); "
			+ "  s.spawn<Int>(async (_) -> await zeroAwaitVal(41)); "
			+ "  zeroAwaitVoid(); zeroAwaitInferred(21); zeroAwaitResult(1); fastAwait(); "
			+ "  final c:Future<Int> = Future.cancelled(); "
			+ "  final st:Future<Int> = Future.stopped(); "
			+ "  return c.isComplete() && st.isComplete() ? 0 : 1; "
			+ "}");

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
