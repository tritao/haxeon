import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.IrVerifier;

/**
 * A method called on a nullable receiver: a nullable number reads as the number (null giving its default, with W1001), and a
 * nullable abstract over a number must be checked first (E1002), as it must be in an assignment. Either way the receiver is
 * converted out of its box, which the IR verifier checks.
 */
class NullableReceiverMain {
	static final POS = "abstract Pos(Int) { public inline function new(v:Int) this = v; "
		+ "public inline function same(other:Pos):Bool return this == other.raw(); inline function raw():Int return this; } "
		+ "function find(flag:Bool):Null<Pos> return flag ? new Pos(3) : null; ";

	static function main():Void {
		try {
			Frontend.compile(POS + "function main():Int return find(true).same(new Pos(3)) ? 42 : 1;");
			throw "a method call on a nullable abstract over Int compiled";
		} catch (error:CompileError) {
			if (error.diagnostic.code != "E1002"
				|| error.diagnostic.message != "Null<Pos> may be null: check it before calling a method on it")
				throw 'unexpected error: ${error.diagnostic.format()}';
		}

		var checked = Frontend.compile(POS + "function main():Int { var found = find(true); "
			+ "return found != null && found.same(new Pos(3)) ? 42 : 1; }");
		IrVerifier.verify(checked);
		if (new IrInterpreter(checked).run(Frontend.functionName("main"), []) != 42)
			throw "a checked nullable abstract receiver did not call its method";

		var numbers = Frontend.compile("@:nullSafety(Off) function main():Int { var m = [\"a\" => -40]; "
			+ "return m.get(\"a\").abs() + m.get(\"b\").abs() + 2; }");
		IrVerifier.verify(numbers);
		if (new IrInterpreter(numbers).run(Frontend.functionName("main"), []) != 42)
			throw "a nullable Int receiver did not read as its value, or null as 0";
		Sys.println("PASS: nullable receivers convert out of their box: numbers read their default, abstracts are checked first");
	}
}
