class Bounds {
	public var low:Int;
	public var high:Int;

	public inline function new(low:Int, high:Int) {
		this.low = low;
		this.high = high;
	}
}

function ordered(a:Int, b:Int):Bounds {
	if (a > b) {
		var tmp = a;
		a = b;
		b = tmp;
	}
	return new Bounds(a, b);
}

function span(bounds:Bounds):Int {
	return bounds.high - bounds.low;
}

@:noInline function width(a:Int, b:Int):Int {
	return span(ordered(a, b));
}

function main():Int {
	if (width(2, 9) != 7 || width(40, 5) != 35)
		return 1;
	var first = ordered(2, 9);
	var second = ordered(9, 2);
	first.low = 0;
	if (first == second || second.low != 2)
		return 2;
	return 42;
}
