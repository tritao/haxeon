import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.formatter.FormatConfig.FormatConfigTools;
import compiler.formatter.Formatter;
import compiler.ir.inspect.IrInterpreter;
import haxe.Exception;

/**
 * Verifies postfix `?` error propagation on `Result<T, E>`, inclusive ranges `a..=b`,
 * `_` numeric separators and `0b` binary literals, and formatter round-trip/idempotency.
 */
class ResultTryAndRangeMain {
	static function main():Void {
		testPostfixTry();
		testInclusiveRanges();
		testNumericLiterals();
		testErrors();
		testFormatting();
		Sys.println("PASS: postfix ?, inclusive ..= ranges, binary/separator literals, and formatting");
	}

	static function testPostfixTry():Void {
		var source = [
			'class Box {',
			'\tpublic final value:Int;',
			'\tpublic function new(value:Int) {',
			'\t\tthis.value = value;',
			'\t}',
			'}',
			'function okInt(n:Int):Result<Int, String> return Ok(n);',
			'function errInt(msg:String):Result<Int, String> return Err(msg);',
			'function okBool(b:Bool):Result<Bool, String> return Ok(b);',
			'function okVoid():Result<Void, String> return Ok();',
			'function errVoid(msg:String):Result<Void, String> return Err(msg);',
			'function addOk():Result<Int, String> {',
			'\tfinal a = okInt(10)?;',
			'\tfinal b = okInt(20)?;',
			'\tfinal c = okInt(7)? + okInt(5)?;',
			'\tfinal d = okInt(9)? - okInt(4)?;',
			'\treturn Ok(a + b + c + d);',
			'}',
			'function addErr():Result<Int, String> {',
			'\tfinal a = okInt(10)?;',
			'\tfinal b = errInt("boom")?;',
			'\treturn Ok(a + b);',
			'}',
			'function voidOk():Result<Void, String> {',
			'\tokVoid()?;',
			'\treturn Ok();',
			'}',
			'function voidErr():Result<Void, String> {',
			'\tokVoid()?;',
			'\terrVoid("void-boom")?;',
			'\treturn Ok();',
			'}',
			'function ternaryAndNullSafe(cond:Bool, box:Null<Box>, fallback:Null<Int>):Result<Int, String> {',
			'\tfinal t1 = cond ? 10 : 20;',
			'\tfinal t2 = cond ? okInt(3)? : okInt(4)?;',
			'\tfinal t3 = cond ? okInt(8)? - 1 : 0;',
			'\tfinal t4 = cond ? (false ? -1 : 2) : 5;',
			'\tfinal t5 = okBool(cond)? ? 100 : 200;',
			'\tfinal safe = box?.value ?? fallback ?? 99;',
			'\treturn Ok(t1 + t2 + t3 + t4 + t5 + safe);',
			'}',
			'function unwrapOr(r:Result<Int, String>, fallback:Int):Int {',
			'\treturn switch r {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(_): fallback;',
			'\t};',
			'}',
			'function main():Int {',
			'\tvar total = 0;',
			'\t// addOk = 10 + 20 + 12 + 5 = 47',
			'\ttotal += unwrapOr(addOk(), -1000);',
			'\t// addErr returns Err("boom") -> fallback 100',
			'\ttotal += unwrapOr(addErr(), 100);',
			'\t// voidOk -> +1, voidErr -> +2',
			'\tswitch voidOk() { case Ok(): total += 1; case Err(_): total -= 1000; }',
			'\tswitch voidErr() { case Ok(): total -= 1000; case Err(e): if (e == "void-boom") total += 2; }',
			'\t// ternaryAndNullSafe(true, new Box(6), null) = 10 + 3 + 7 + 2 + 100 + 6 = 128',
			'\ttotal += unwrapOr(ternaryAndNullSafe(true, new Box(6), null), -1000);',
			'\t// ternaryAndNullSafe(false, null, 11) = 20 + 4 + 0 + 5 + 200 + 11 = 240',
			'\ttotal += unwrapOr(ternaryAndNullSafe(false, null, 11), -1000);',
			'\t// total = 47 + 100 + 1 + 2 + 128 + 240 = 518',
			'\treturn total;',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		if (result != 518)
			throw new Exception('postfix `?` runtime test returned $result, expected 518');

		// Also verify postfix `?` inside an `async` function compiles cleanly.
		Frontend.compile([
			'import std.async.Future;',
			'function okInt(n:Int):Result<Int, String> return Ok(n);',
			'async function fetchSum():Future<Result<Int, String>> {',
			'\tfinal x = okInt(1)?;',
			'\tfinal y = await Future.resolved(2);',
			'\treturn Ok(x + y);',
			'}',
			'function main():Int { fetchSum(); return 0; }'
		].join("\n"));
	}

	static function testInclusiveRanges():Void {
		var source = [
			'function main():Int {',
			'\tvar sum = 0;',
			'\t// 1..=5 => 1 + 2 + 3 + 4 + 5 = 15',
			'\tfor (i in 1..=5) sum += i;',
			'\t// 0..=0 => runs once with 0 (+10)',
			'\tfor (i in 0..=0) {',
			'\t\tif (i == 0) sum += 10;',
			'\t}',
			'\t// 5..=3 => empty (runs 0 times)',
			'\tfor (i in 5..=3) sum += 1000;',
			'\t// Int.MAX - 1..=Int.MAX => runs twice without overflow (+20)',
			'\tvar maxCount = 0;',
			'\tfor (i in Int.MAX - 1..=Int.MAX) {',
			'\t\tif (i == Int.MAX - 1 || i == Int.MAX) maxCount++;',
			'\t}',
			'\tif (maxCount == 2) sum += 20;',
			'\t// Int.MAX..=Int.MAX => runs once without overflow (+30)',
			'\tvar singleMax = 0;',
			'\tfor (i in Int.MAX..=Int.MAX) singleMax++;',
			'\tif (singleMax == 1) sum += 30;',
			'\t// break and continue (including continue on the last iteration)',
			'\tvar bcSum = 0;',
			'\tfor (i in 1..=6) {',
			'\t\tif (i == 2 || i == 6) continue;',
			'\t\tif (i == 5) break;',
			'\t\tbcSum += i;',
			'\t}',
			'\t// bcSum = 1 + 3 + 4 = 8',
			'\tsum += bcSum;',
			'\t// continue on last iteration must terminate',
			'\tvar contLast = 0;',
			'\tfor (i in 1..=3) {',
			'\t\tcontLast++;',
			'\t\tif (i == 3) continue;',
			'\t}',
			'\t// contLast = 3',
			'\tsum += contLast;',
			'\t// negative bounds: -3..=-1 => -3 + -2 + -1 = -6 (abs => +6)',
			'\tvar negSum = 0;',
			'\tfor (i in -3..=-1) negSum += i;',
			'\tif (negSum == -6) sum += 6;',
			'\t// discarded loop variable',
			'\tvar ticks = 0;',
			'\tfor (_ in 1..=4) ticks++;',
			'\tsum += ticks;',
			'\t// array comprehension with inclusive range',
			'\tfinal arr = [for (i in 1..=4) i * 2];',
			'\tif (arr.length == 4 && arr[0] == 2 && arr[3] == 8) sum += 4;',
			'\t// total = 15 + 10 + 20 + 30 + 8 + 3 + 6 + 4 + 4 = 100',
			'\treturn sum;',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		if (result != 100)
			throw new Exception('inclusive range runtime test returned $result, expected 100');
	}

	static function testNumericLiterals():Void {
		var source = [
			'function main():Int {',
			'\tfinal million = 1_000_000;',
			'\tfinal hex = 0xFF_00;',
			'\tfinal pi = 3.14_15;',
			'\tfinal bin1 = 0b1010_0101;',
			'\tfinal bin2 = 0B1111_0000;',
			'\tfinal binZero = 0b0;',
			'\tfinal binNeg = -0b1010;',
			'\tfinal ok = million == 1000000 && hex == 65280 && pi > 3.14 && pi < 3.15 && bin1 == 165 && bin2 == 240 && binZero == 0 && binNeg == -10;',
			'\treturn ok ? 42 : 0;',
			'}'
		].join("\n");
		var ir = Frontend.compile(source);
		var result = new IrInterpreter(ir).run("Main.main");
		if (result != 42)
			throw new Exception('numeric literal runtime test returned $result, expected 42');
	}

	static function testErrors():Void {
		expectError("empty binary literal", "function main():Int return 0b;",
			"Binary literal requires at least one digit");
		expectError("leading underscore in binary literal", "function main():Int return 0b_101;",
			"Numeric separator must appear between digits");
		expectError("trailing underscore in binary literal", "function main():Int return 0b101_;",
			"Numeric separator must appear between digits");
		expectError("consecutive underscores in binary literal", "function main():Int return 0b1__0;",
			"Numeric separator must appear between digits");
		expectError("key => value with inclusive range", "function main():Int { for (k => v in 1..=5) {} return 0; }",
			"Inclusive range '..=' cannot be used with key => value iteration");
	}

	static function testFormatting():Void {
		var config = FormatConfigTools.make(4, false);
		var canonical = [
			'function demo(cond:Bool):Result<Int, String> {',
			'\tfinal a = okInt(1_000_000)?;',
			'\tfinal b = okInt(0b1010_0101)? + okInt(0xFF_00)?;',
			'\tfinal c = okInt(10)? - okInt(3)?;',
			'\tfinal d = cond ? okInt(1)? : okInt(2)?;',
			'\tfinal e = cond ? okInt(4)? - 1 : 0;',
			'\tfinal f = cond ? 1 : 2;',
			'\tfinal g = 3.14_15;',
			'\tvar total = 0;',
			'\tfor (i in 1..=10) total += i;',
			'\tfor (i in -5..=-1) total += i;',
			'\tfor (i in Int.MAX - 1..=Int.MAX)',
			'\t\ttotal += 1;',
			'\treturn Ok(a + b + c + d + e + f + total + Std.int(g));',
			'}',
			''
		].join("\n");
		var first = Formatter.format(canonical, config);
		if (first == null)
			throw new Exception("Formatter.format returned null for canonical input");
		if (first != canonical)
			throw new Exception('Formatter.format changed already-formatted input:\n--- got ---\n$first\n--- want ---\n$canonical');
		var second = Formatter.format(first, config);
		if (second != first)
			throw new Exception('Formatter.format was not idempotent:\n$second');

		var messy = [
			'function demo(cond:Bool):Result<Int, String> {',
			'  final a = okInt(1_000_000) ? ;',
			'  final b = okInt(0b1010_0101) ? + okInt(0xFF_00) ? ;',
			'  final c = okInt(10) ? - okInt(3) ? ;',
			'  final d = cond?okInt(1)?:okInt(2)?;',
			'  final e = cond?okInt(4)?-1:0;',
			'  final f = cond?1:2;',
			'  var total = 0;',
			'  for (i in 1 ..= 10) total += i;',
			'  for (i in -5 ..= -1) total += i;',
			'  return Ok(a + b + c + d + e + f + total);',
			'}',
			''
		].join("\n");
		var formatted = Formatter.format(messy, config);
		if (formatted == null)
			throw new Exception("Formatter.format returned null for messy input");
		var expected = [
			'function demo(cond:Bool):Result<Int, String> {',
			'\tfinal a = okInt(1_000_000)?;',
			'\tfinal b = okInt(0b1010_0101)? + okInt(0xFF_00)?;',
			'\tfinal c = okInt(10)? - okInt(3)?;',
			'\tfinal d = cond ? okInt(1)? : okInt(2)?;',
			'\tfinal e = cond ? okInt(4)? - 1 : 0;',
			'\tfinal f = cond ? 1 : 2;',
			'\tvar total = 0;',
			'\tfor (i in 1..=10) total += i;',
			'\tfor (i in -5..=-1) total += i;',
			'\treturn Ok(a + b + c + d + e + f + total);',
			'}',
			''
		].join("\n");
		if (formatted != expected)
			throw new Exception('Formatter.format mismatch on messy input:\n--- got ---\n$formatted\n--- want ---\n$expected');
		if (Formatter.format(formatted, config) != formatted)
			throw new Exception('Formatter.format was not idempotent on messy input:\n$formatted');
	}

	static function expectError(label:String, source:String, expectedMessage:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.message.indexOf(expectedMessage) < 0)
				throw new Exception('Expected "$expectedMessage" for $label, got: ${error.diagnostic.message}');
			return;
		}
		throw new Exception('Expected compile error for $label');
	}
}
