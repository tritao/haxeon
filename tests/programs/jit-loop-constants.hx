// Repeated nonzero literals in nested loops share spare registers. Keep arguments
// live and use more distinct constants than there are spare registers.
@:noInline function accumulate(n:Int, a:Float, b:Float, c:Float, d:Float, e:Float, f:Float, g:Float, h:Float):Float {
	var sum = 0.0;
	for (i in 0...n) {
		for (j in 0...2) {
			sum += a * 0.125 + b * 0.25 + c * 0.375 + d * 0.5;
			sum += e * 0.625 + f * 0.75 + g * 0.875 + h * 1.25;
			sum += (j == 0 ? 0.125 : 0.25);
		}
	}
	return sum;
}

@:noInline function weighted(values:Array<Float>, n:Int):Float {
	var sum = 0.0;
	for (i in 0...n)
		sum += values[i] * 0.5 + 0.125;
	return sum;
}

function main():Int {
	if (accumulate(2, 1, 2, 3, 4, 5, 6, 7, 8) != 110.75)
		return 1;
	if (weighted([], 0) != 0.0 || weighted([1.0, 3.0], 2) != 2.25)
		return 2;
	try {
		weighted([1.0], 2);
		return 3;
	} catch (_:Dynamic) {}
	return 42;
}
