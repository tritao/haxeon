import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Diagnostic.CompileError;
import compiler.types.TypedAst.NonExceptionThrow;
import compiler.types.typing.TypingFailure;

/**
 * The typer records each `throw` whose value's static type is not Exception or a subclass of it (`TypedProgram.nonExceptionThrows`,
 * which `haxeon lint --only throw-non-exception` reports), statement or expression, and only those: a throw of an exception, a nullable
 * one, or a subclass is not one, and neither is any throw of a body whose typing failed, before the throw or after, in a function or in
 * a field initializer (which recovers in its class's output), nor a throw the compiler wrote (`ScopeMetadata.Generated`).
 */
class NonExceptionThrowsMain {
	static final program = [
		'import std.Exception;',
		'class Failure extends Exception {}',
		'enum Problem { Broken; }',
		'class Holder {',
		'	public var f:Int = if (Std.random(2) > 5) throw "initializer" else 1;',
		'	public function new() {}',
		'	public function method():Void throw 42;',
		'}',
		'function text():Void throw "text";',
		'function dynamicValue(value:Dynamic):Void throw value;',
		'function problem():Void throw Broken;',
		'function exception():Void throw new Exception("exception");',
		'function subclass():Void throw new Failure("subclass");',
		'function nullable(e:Null<Exception>):Void throw e;',
		'function rethrow():Void { try text() catch (e:Exception) throw e; }',
		'function rethrowAny():Void { try text() catch (e:Dynamic) throw e; }',
		'function inExpression(n:Int):Int return n > 0 ? n : throw "negative";',
		'function exceptionInExpression(n:Int):Int return n > 0 ? n : throw new Failure("negative");',
		'function inLambda():Void { var f = () -> throw "lambda"; f(); }',
		// The checks the compiler writes out for Type's enum functions, at the call and in the enum's creator, are its own.
		'function created(held:Enum<Problem>):Array<Problem> return [Type.createEnumIndex(Problem, 0), Type.createEnum(Problem, "Broken"), Type.createEnumIndex(held, 0)];',
		'function main():Void { trace(new Holder().f); trace(created(Problem)); }'
	].join("\n");

	static final failing = [
		'class Box {',
		'	public var f:Int = { if (Std.random(2) > 5) throw "failed initializer"; var m = new Map(); 1; };',
		'	public var g:Int = if (Std.random(2) > 5) throw "good initializer" else 1;',
		'	public function new() {}',
		'}',
		'function kept():Void throw "kept";',
		'function failsEarly():Void { var s:String = 1; throw "early"; }',
		'function failsLate():Void { throw "late"; var m = new Map(); }',
		'function main():Void { kept(); failsEarly(); failsLate(); trace(new Box().f); }'
	].join("\n");

	static function main():Void {
		// In `compat = ["haxe"]`, raw String throws are preserved and reported as non-exception throws.
		expect("compat-haxe typed program", lines(analyze(program, true)), [
			"5: String", "7: Int", "9: String", "10: Dynamic", "11: Problem", "16: Dynamic", "17: String", "19: String"
		]);
		// In pure Haxeon (`compatHaxe: false`), `throw (expr:String)` lowers directly to `new Exception(expr)` with
		// zero non-exception findings, while non-String / non-Exception throws (Int, Dynamic, Problem) still report.
		var pureProgram = [
			'import std.Exception;',
			'class Failure extends Exception {}',
			'enum Problem { Broken; }',
			'class Holder {',
			'\tpublic var f:Int = if (std.process.Environment.arguments().length > 5) throw "initializer" else 1;',
			'\tpublic function new() {}',
			'\tpublic function method():Void throw 42;',
			'}',
			'function text():Void throw "text";',
			'function dynamicValue(value:Dynamic):Void throw value;',
			'function problem():Void throw Broken;',
			'function exception():Void throw new Exception("exception");',
			'function subclass():Void throw new Failure("subclass");',
			'function nullable(e:Null<Exception>):Void throw e;',
			'function rethrow():Void { try text() catch (e:Exception) throw e; }',
			'function rethrowAny():Void { try text() catch (e:Dynamic) throw e; }',
			'function inExpression(n:Int):Int return n > 0 ? n : throw "negative";',
			'function exceptionInExpression(n:Int):Int return n > 0 ? n : throw new Failure("negative");',
			'function inLambda():Void { var f = () -> throw "lambda"; f(); }',
			'function main():Void { trace(new Holder().f); }'
		].join("\n");
		expect("pure Haxeon typed program", lines(analyze(pureProgram, false)), [
			"7: Int", "10: Dynamic", "11: Problem", "16: Dynamic"
		]);
		var failure:Null<TypingFailure> = null;
		var c = compiler(true);
		c.update("Main.hx", failing);
		try {
			c.analyze("Main");
		} catch (error:TypingFailure) {
			failure = error;
		} catch (error:CompileError) {
			throw 'The failing program failed outside its bodies: ${error.formatAll()}';
		}
		if (failure == null)
			throw "The failing program typed";
		if (failure.diagnostics.length != 3)
			throw 'Expected three failed bodies, got: ${failure.formatAll()}';
		expect("failed program", lines(failure.nonExceptionThrows), ["3: String", "6: String"]);
		testRuntimeStringThrowAutoLowering();
		Sys.println("PASS: the typer auto-lowers String throws in pure Haxeon and records non-exception throws");
	}

	/** Verifies `try throw "boom" catch (e:Exception)` yields a direct `Exception` (not `ValueException`) at runtime,
	 *  with zero W1010 warnings, while `compat = ["haxe"]` preserves raw String throws for `catch (s:String)`. */
	static function testRuntimeStringThrowAutoLowering():Void {
		var pureSource = [
			'@:nullSafety(Strict) class Main {',
			'\tstatic function fail():Void {',
			'\t\tvar detail = "boom";',
			'\t\tthrow detail;',
			'\t}',
			'\tpublic static function check():String {',
			'\t\ttry {',
			'\t\t\tfail();',
			'\t\t\treturn "no-throw-1";',
			'\t\t} catch (e:Exception) {',
			'\t\t\tif (e.message != "boom") return "msg1:" + e.message;',
			'\t\t\tif (e is ValueException) return "wrapped1";',
			'\t\t\tif (e.native != e) return "native1";',
			'\t\t}',
			'\t\t// Expression-position throw of interpolated String also lowers to direct Exception.',
			'\t\ttry {',
			'\t\t\tvar tag = "seven";',
			"\t\t\tvar x:Int = tag.byteLength() > 0 ? throw 'bad $tag' : 0;",
			'\t\t\treturn "no-throw-2:" + x;',
			'\t\t} catch (e:Exception) {',
			'\t\t\tif (e.message != "bad seven") return "msg2:" + e.message;',
			'\t\t\tif (e is ValueException) return "wrapped2";',
			'\t\t}',
			'\t\treturn "ok";',
			'\t}',
			'\tpublic static function main():Int return check() == "ok" ? 0 : 1;',
			'}',
			''
		].join("\n");
		var pureCompiler = new Compiler("stdlib");
		pureCompiler.update("Main.hx", pureSource);
		var compiled = pureCompiler.compile("Main");
		var warnings = pureCompiler.warnings(compiled.moduleNames);
		if (warnings.length != 0)
			throw 'Pure Haxeon String throws emitted unexpected warnings: '
				+ [for (w in warnings) w.format()].join("; ");
		var pureResult:Dynamic = new compiler.ir.inspect.IrInterpreter(compiled.ir).run("Main.check");
		if (pureResult != "ok")
			throw 'Pure Haxeon String throw runtime check failed with result: $pureResult';

		// Under `compat = ["haxe"]`, raw String throws remain raw Strings (not auto-wrapped in `Exception`),
		// so legacy `catch (s:String)` still matches and `catch (d:Dynamic)` observes a String rather than Exception.
		var compatSource = [
			'class Main {',
			'\tpublic static function main():Int {',
			'\t\ttry {',
			'\t\t\tthrow "legacy";',
			'\t\t} catch (d:Dynamic) {',
			'\t\t\tif (d is Exception) return 1;',
			'\t\t\treturn Std.string(d) == "legacy" ? 0 : 2;',
			'\t\t}',
			'\t\treturn 3;',
			'\t}',
			'}',
			''
		].join("\n");
		var compatCompiler = new Compiler("stdlib");
		compatCompiler.options = new CompileOptions({compatHaxe: true});
		compatCompiler.update("Main.hx", compatSource);
		var compatResult:Dynamic = new compiler.ir.inspect.IrInterpreter(compatCompiler.compile("Main").ir)
			.run("Main.main");
		if (compatResult != 0)
			throw 'compat=haxe String throw runtime check failed with result: $compatResult';
	}

	static function compiler(compatHaxe:Bool = true):Compiler {
		var c = new Compiler("stdlib");
		c.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)], compatHaxe: compatHaxe});
		return c;
	}

	static function analyze(source:String, compatHaxe:Bool = true):Array<NonExceptionThrow> {
		var c = compiler(compatHaxe);
		c.update("Main.hx", source);
		return c.analyze("Main").nonExceptionThrows;
	}

	/**
	 * `line: type` of each throw of the test's source, once each, in line order: a body typed twice (a specialization) records its throws
	 * twice. The standard library modules every program has (`RuntimeType.programModules`) have throws of their own, which are left out.
	 */
	static function lines(throws:Array<NonExceptionThrow>):Array<String> {
		var result:Array<String> = [];
		for (thrown in throws) {
			if (thrown.span.file.isStandardLibrarySource)
				continue;
			var line = '${thrown.span.file.lineColumnAt(thrown.span.start).line}: ${thrown.thrown}';
			if (result.indexOf(line) < 0)
				result.push(line);
		}
		result.sort((left, right) -> Needed.present(Std.parseInt(left.split(":")[0]), "left line")
			- Needed.present(Std.parseInt(right.split(":")[0]), "right line"));
		return result;
	}

	static function expect(label:String, actual:Array<String>, expected:Array<String>):Void
		if (actual.join(", ") != expected.join(", "))
			throw '$label: expected non-exception throws [${expected.join(", ")}], got [${actual.join(", ")}]';
}
