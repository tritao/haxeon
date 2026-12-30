/*
 * The Great Computer Language Shootout
 * http://shootout.alioth.debian.org/
 *
 * Contributed by Ian Martins
 * modified by hanabi1224
 */
#if !wasm
import std.process.Environment;
#end
import runtime.NumberText;
import std.bytes.Bytes;

class App {
	private static function eval_A(i:Int, j:Int):Float {
		return 1.0 / ((i + j) * (i + j + 1) / 2 + i + 1);
	}

	private static function eval_A_times_u(N:Int, u:Array<Float>, Au:Array<Float>) {
		for (i in 0...N) {
			var sum = 0.0;
			for (j in 0...N)
				sum += eval_A(i, j) * u[j];
			Au[i] = sum;
		}
	}

	private static function eval_At_times_u(N:Int, u:Array<Float>, Au:Array<Float>) {
		for (i in 0...N) {
			var sum = 0.0;
			for (j in 0...N)
				sum += eval_A(j, i) * u[j];
			Au[i] = sum;
		}
	}

	private static function eval_AtA_times_u(N:Int, u:Array<Float>, AtAu:Array<Float>) {
		var v = [for (_ in 0...N) 0.0];
		eval_A_times_u(N, u, v);
		eval_At_times_u(N, v, AtAu);
	}

	public static function main() {
		var N = NumberText.parseIntPrefix(Environment.arguments()[0]);
		if (N == null)
			N = 2000;

		var u = [for (_ in 0...N) 1.0];
		var v = [for (_ in 0...N) 0.0];
		for (_ in 0...10) {
			eval_AtA_times_u(N, u, v);
			eval_AtA_times_u(N, v, u);
		}
		var vBv = 0.0;
		var vv = 0.0;
		for (i in 0...N) {
			vBv += u[i] * v[i];
			vv += v[i] * v[i];
		}
		var digits = Bytes.ofString('${Math.sqrt(vBv / vv)}');
		println(digits.getString(0, digits.length < 11 ? digits.length : 11) + "\n");
	}
}
