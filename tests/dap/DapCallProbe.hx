// Functions the DAP test calls by evaluation, with more arguments than the processor passes in registers, and by the name of
// their class. Each answer has a digit per argument, so one passed in the wrong place or order is seen.
import calls.Pick;

class Digit {
	public final value:Int;

	public function new(value:Int)
		this.value = value;

	// A static of a class with instances, which has a global the class's name reads.
	public static function tens(value:Int):Int
		return value * 10;

	// `this` takes the first integer register, so the last of these goes on the stack sooner.
	public function before(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int):Int
		return DapCallProbe.eight(value, a, b, c, d, e, f, g);
}

class DapCallProbe {
	public static function eight(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int, h:Int):Int
		return a * 10000000 + b * 1000000 + c * 100000 + d * 10000 + e * 1000 + f * 100 + g * 10 + h;

	static function seven(a:Digit, b:Digit, c:Digit, d:Digit, e:Digit, f:Digit, g:Digit):Int
		return eight(0, a.value, b.value, c.value, d.value, e.value, f.value, g.value);

	// An odd number of floats, then integers on the stack: a call with its stack misaligned faults in the string's formatting.
	static function mixed(x:Float, a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int, last:Float):String
		return x + ":" + eight(0, a, b, c, d, e, f, g) + ":" + last;

	static function floats(a:Float, b:Float, c:Float, d:Float, e:Float, f:Float, g:Float, h:Float, i:Float,
			j:Float):Float
		return a * 1e9 + b * 1e8 + c * 1e7 + d * 1e6 + e * 1e5 + f * 1e4 + g * 1e3 + h * 1e2 + i * 10 + j;

	static function narrow(a:Bool, b:Float32, c:Bool, d:Float32, e:Bool, f:Float32, g:Int, h:Bool, i:Float32):Float
		return (a ? 1e8 : 0) + b * 1e7 + (c ? 1e6 : 0) + d * 1e5 + (e ? 1e4 : 0) + f * 1e3 + g * 1e2 + (h ? 10 : 0) + i;

	// Past ARM64's 8 registers of each kind, and x86-64's.
	static function ten(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int, g:Int, h:Int, i:Int, j:Int):Int
		return eight(a, b, c, d, e, f, g, h) * 100 + i * 10 + j;

	static function both(a:Int, k:Float, b:Int, l:Float, c:Int, m:Float, d:Int, n:Float, e:Int, o:Float, f:Int, p:Float,
			g:Int,
			q:Float, h:Int, r:Float, i:Int, s:Float, j:Int, t:Float):String
		return ten(a, b, c, d, e, f, g, h, i, j) + ":" + floats(k, l, m, n, o, p, q, r, s, t);

	static function work():Int {
		var one = new Digit(1), two = new Digit(2), three = new Digit(3), four = new Digit(4);
		var half:Float = 0.5, yes = true;
		// Evaluation names a function by a variable that holds it.
		var sum = eight, digits = seven, text = mixed, decimals = floats, flags = narrow;
		var total = sum(1, 2, 3, 4, 5, 6, 7, 8) + digits(one, two, three, four, one, two, three); // @stop
		total += text(half, 1, 2, 3, 4, 5, 6, 7, half).byteLength();
		total += decimals(1, 2, 3, 4, 5, 6, 7, 8, 9, 1).toInt();
		total += flags(yes, 2, yes, 4, yes, 6, 7, yes, 9).toInt();
		total += four.before(1, 2, 3, 4, 5, 6, 7) + one.value + two.value + three.value;
		total += both(1, 2, 3, 4, 5, 6, 7, 8, 9, 1, 2, 3, 4, 5, 6, 7, 8, 9, 1, 2).byteLength();
		total += Digit.tens(1) + Pick.twice(1) + others.Pick.twice(1);
		return total;
	}

	static function main() {
		println(work());
	}
}
