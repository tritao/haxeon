import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.inspect.IrInterpreter;
import std.Exception;

/**
 * Verifies `Float32Methods` statics and instance methods as well as the `Numeric`, `Signed`, `Integer`, and `Floating`
 * generic marker interfaces (constraint satisfaction, operator typing, monomorphization/IR execution, and compile-time
 * rejections).
 */
class NumericGenericsMain {
	static function main():Void {
		testFloat32Methods();
		testNumericGenericsRuntime();
		testConstraintRejections();
		println("PASS: Float32Methods and Numeric/Signed/Integer/Floating generics");
	}

	static function testFloat32Methods():Void {
		var source = '
			function main():Int {
				var ok = 0;
				var a:Float32 = -3.5;
				var b:Float32 = 2.25;
				var zero:Float32 = 0.0;

				if (Float32.MIN < zero && Float32.MAX > zero && Float32.MIN == -Float32.MAX) ok += 1;
				if (Float32.PI > (3.14 : Float32) && Float32.PI < (3.15 : Float32)) ok += 2;
				if (Float32.E > (2.71 : Float32) && Float32.E < (2.72 : Float32)) ok += 4;
				if (Float32.NaN.isNaN() && !Float32.NaN.isFinite()) ok += 8;
				if (!Float32.POSITIVE_INFINITY.isFinite() && !Float32.NEGATIVE_INFINITY.isFinite()) ok += 16;
				if (a.abs() == (3.5 : Float32) && a.isFinite() && !a.isNaN()) ok += 32;
				if (a.min(b) == a && a.max(b) == b) ok += 64;
				if (a.clamp((0.0 : Float32), (5.0 : Float32)) == zero && b.clamp((0.0 : Float32), (2.0 : Float32)) == (2.0 : Float32)) ok += 128;
				if (a.floor() == (-4.0 : Float32) && a.ceil() == (-3.0 : Float32) && a.truncate() == (-3.0 : Float32)) ok += 256;
				if ((2.5 : Float32).round() == (3.0 : Float32) && (-2.5 : Float32).round() == (-2.0 : Float32)) ok += 512;
				if (b.toFloat() == 2.25 && a.toInt() == -3 && b.toInt() == 2) ok += 1024;
				return ok;
			}
		';
		var program = Frontend.compile(source);
		var result = new IrInterpreter(program).run("Main.main");
		if (result != 2047)
			throw new Exception('Float32Methods runtime check failed: expected 2047, got $result');
	}

	static function testNumericGenericsRuntime():Void {
		var source = '
			struct Vec2<T:Numeric> {
				public var x:T;
				public var y:T;

				public function add(other:Vec2<T>):Vec2<T> {
					return new Vec2(x + other.x, y + other.y);
				}
			}

			function clamp<T:Numeric>(v:T, lo:T, hi:T):T {
				return v < lo ? lo : v > hi ? hi : v;
			}

			function negate<T:Signed>(x:T):T {
				return -x;
			}

			function bitAnd<T:Integer>(a:T, b:T):T {
				return a & b;
			}

			function bitOps<T:Integer>(a:T, b:T):T {
				return ((a | b) ^ (a & b)) << 1;
			}

			function bitNot<T:Integer>(x:T):T {
				return ~x;
			}

			function lerp<T:Floating>(a:T, b:T, t:T):T {
				return a + (b - a) * t;
			}

			function sumWithZero<T:Numeric>(a:T, b:T):T {
				var z:T = 0;
				return z + a + b;
			}

			function main():Int {
				var ok = 0;

				// clamp<T:Numeric> with Int, Float, Float32, Int64
				if (clamp(15, 0, 10) == 10 && clamp(-5, 0, 10) == 0 && clamp(5, 0, 10) == 5) ok += 1;
				if (clamp(1.5, 0.0, 1.0) == 1.0 && clamp(0.5, 0.0, 1.0) == 0.5) ok += 2;
				var f32c:Float32 = clamp((2.5 : Float32), (0.0 : Float32), (2.0 : Float32));
				if (f32c == (2.0 : Float32)) ok += 4;
				var i64c:Int64 = clamp((50 : Int64), (10 : Int64), (40 : Int64));
				if (i64c == (40 : Int64)) ok += 8;

				// Vec2<T:Numeric>.add with Int, Float, Float32
				var vi = new Vec2(1, 2).add(new Vec2(3, 4));
				if (vi.x == 4 && vi.y == 6) ok += 16;
				var vf = new Vec2(1.5, 2.5).add(new Vec2(0.5, 1.5));
				if (vf.x == 2.0 && vf.y == 4.0) ok += 32;
				var vf32 = new Vec2((1.0 : Float32), (2.0 : Float32)).add(new Vec2((3.0 : Float32), (4.0 : Float32)));
				if (vf32.x == (4.0 : Float32) && vf32.y == (6.0 : Float32)) ok += 64;

				// negate<T:Signed> with Int, Float, Float32, Int64
				if (negate(7) == -7 && negate(1.25) == -1.25) ok += 128;
				if (negate((2.5 : Float32)) == (-2.5 : Float32) && negate((9 : Int64)) == (-9 : Int64)) ok += 256;

				// bitAnd / bitOps / bitNot<T:Integer> with Int, Int64
				if (bitAnd(0x0F, 0x3C) == 0x0C && bitAnd((0xFF : Int64), (0x0F : Int64)) == (0x0F : Int64)) ok += 512;
				if (bitOps(6, 3) == 10 && bitNot(0) == -1) ok += 1024;

				// lerp<T:Floating> with Float and Float32
				if (lerp(10.0, 20.0, 0.25) == 12.5) ok += 2048;
				if (lerp((10.0 : Float32), (20.0 : Float32), (0.5 : Float32)) == (15.0 : Float32)) ok += 4096;

				// Numeric literal 0 coerced to T:Numeric
				if (sumWithZero(3, 4) == 7 && sumWithZero(1.5, 2.5) == 4.0 && sumWithZero((1.0 : Float32), (2.0 : Float32)) == (3.0 : Float32)) ok += 8192;

				return ok;
			}
		';
		var program = Frontend.compile(source);
		var result = new IrInterpreter(program).run("Main.main");
		if (result != 16383)
			throw new Exception('Numeric generics runtime check failed: expected 16383, got $result');
	}

	static function testConstraintRejections():Void {
		expectError("String for T:Numeric",
			'function clamp<T:Numeric>(v:T, lo:T, hi:T):T return v < lo ? lo : v > hi ? hi : v;'
			+ ' function main():Int { clamp("a", "b", "c"); return 0; }');

		expectError("Bool for T:Numeric",
			'function clamp<T:Numeric>(v:T, lo:T, hi:T):T return v < lo ? lo : v > hi ? hi : v;'
			+ ' function main():Int { clamp(true, false, true); return 0; }');

		expectError("Class for T:Numeric",
			'class Box { public function new() {} }'
			+ ' function id<T:Numeric>(x:T):T return x;'
			+ ' function main():Int { id(new Box()); return 0; }');

		expectError("UInt32 for T:Signed",
			'function negate<T:Signed>(x:T):T return -x;'
			+ ' function main():Int { var u:UInt32 = 5; negate(u); return 0; }');

		expectError("Float for T:Integer",
			'function bitAnd<T:Integer>(a:T, b:T):T return a & b;'
			+ ' function main():Int { bitAnd(1.0, 2.0); return 0; }');

		expectError("Int for T:Floating",
			'function lerp<T:Floating>(a:T, b:T, t:T):T return a + (b - a) * t;'
			+ ' function main():Int { lerp(1, 2, 0); return 0; }');

		expectError("Unary negate on T:Numeric (not Signed)",
			'function badNeg<T:Numeric>(x:T):T return -x;'
			+ ' function main():Int { return badNeg(1); }');

		expectError("Bitwise and on T:Numeric (not Integer)",
			'function badBit<T:Numeric>(a:T, b:T):T return a & b;'
			+ ' function main():Int { return badBit(1, 2); }');
	}

	static function expectError(label:String, source:String):Void {
		try {
			Frontend.compile(source);
		} catch (_:CompileError) {
			return;
		}
		throw new Exception('$label: expected compile error, but source compiled');
	}
}
