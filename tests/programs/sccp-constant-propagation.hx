// Sparse Conditional Constant Propagation (IrSccp):
// - Constant branches and phi merges across executable edges only.
// - Constant switch folding and dead-branch elimination (including guarded div-by-zero).
// - Loop with both a constant-valued phi and a varying induction variable.
// - Non-null allocation vs null comparison folding.
// - Float arithmetic and comparison folding.

class Box {
	public var v:Int;

	public function new(v:Int) {
		this.v = v;
	}
}

inline function choose(flag:Bool, x:Int):Int {
	var base = flag ? 10 : 20;
	var scale = base == 10 ? 3 : 0;
	// When flag is true, scale == 3 and the else branch (with div-by-zero) is unreachable.
	return scale != 0 ? (x + base) * scale : Math.trunc(x / scale);
}

inline function switchMode(mode:Int, x:Int):Int {
	return switch mode {
		case 0: x + 1;
		case 1: x * 2;
		case 2: x - 5;
		default: 0;
	};
}

function loopWithConstPhi(n:Int):Int {
	var acc = 0;
	var step = 7;
	var i = 0;
	while (i < n) {
		if (step == 7) {
			acc += step;
		} else {
			step = 99;
		}
		i++;
	}
	return acc + step;
}

function loopWithMultipleConstPhis(n:Int):Int {
	var acc = 0;
	var stepA = 3;
	var stepB = 4;
	var i = 0;
	while (i < n) {
		if (stepA == 3 && stepB == 4) {
			acc += stepA + stepB;
		} else {
			stepA = 99;
			stepB = 88;
		}
		i++;
	}
	return acc + stepA + stepB;
}

function nullCheckFold(flag:Bool):Int {
	var b:Null<Box> = new Box(42);
	if (b == null)
		return -1;
	var n:Null<Box> = null;
	if (n != null)
		return -2;
	var mixed:Null<Box> = flag ? b : n;
	return mixed == null ? 1 : mixed.v;
}

function floatFold():Float {
	var a = 1.5;
	var b = 2.5;
	var c = a + b;
	return c == 4.0 ? c * 3.0 : -1.0;
}

function main():Int {
	if (choose(true, 4) != 42)
		throw "choose(true) failed";
	if (switchMode(1, 21) != 42)
		throw "switchMode(1) failed";
	if (switchMode(2, 47) != 42)
		throw "switchMode(2) failed";
	if (loopWithConstPhi(5) != 42)
		throw "loopWithConstPhi failed";
	if (loopWithMultipleConstPhis(5) != 42)
		throw "loopWithMultipleConstPhis failed";
	if (nullCheckFold(true) != 42)
		throw "nullCheckFold(true) failed";
	if (nullCheckFold(false) != 1)
		throw "nullCheckFold(false) failed";
	if (floatFold() != 12.0)
		throw "floatFold failed";
	return 42;
}
