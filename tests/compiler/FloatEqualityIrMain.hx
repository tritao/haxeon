import compiler.Frontend;
import compiler.ir.inspect.IrInterpreter;

/** The reference interpreter must use IEEE equality even when an SSA value compares with itself. */
class FloatEqualityIrMain {
	static function main():Void {
		var interpreter = new IrInterpreter(Frontend.compile('function same(value:Float):Bool return value == value; '
			+ 'function equal(a:Float,b:Float):Bool return a == b; function main():Int return 42;'));
		var nan = runtime.FloatBits.fromInt64(std.Int64.make(0xfff80000, 1));
		var positiveInfinity = runtime.FloatBits.fromInt64(std.Int64.make(0x7ff00000, 0));
		var negativeInfinity = runtime.FloatBits.fromInt64(std.Int64.make(0xfff00000, 0));
		if (interpreter.run(Frontend.functionName("same"), [nan]))
			throw "NaN compared equal to itself in the IR interpreter";
		if (!interpreter.run(Frontend.functionName("equal"), [0.0, -0.0])) throw "zero signs compared unequal";
		if (interpreter.run(Frontend.functionName("equal"), [positiveInfinity, negativeInfinity]))
			throw "opposite infinities compared equal";
		if (!interpreter.run(Frontend.functionName("same"), [positiveInfinity]))
			throw "infinity did not compare equal to itself";
		println("PASS: the IR interpreter uses IEEE Float equality");
	}
}
