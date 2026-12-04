// Int32 and Float64 are Int and Float under the names of their width (ADR 0024): the same types, so they mix with no
// conversion anywhere a number goes, and a struct lays them out at 4 and 8 bytes.
struct Sample {
	public var count:Int32 = 3;
	public var weight:Float64 = 0.5;

	public function new() {}
}

class Counter {
	public var total:Int32 = 0;

	public function new() {}

	public function add(amount:Int):Int32 {
		total += amount;
		return total;
	}
}

function scale(value:Float64, by:Float):Float
	return value * by;

function main():Int {
	var count:Int = 7, wide:Int32 = count + 1, ratio:Float64 = 0.25, plain:Float = ratio * 2;
	if (wide != 8 || plain != 0.5 || scale(plain, 4) != 2.0)
		return 1;
	var counter = new Counter();
	counter.add(wide);
	var total:Int = counter.add(2);
	if (total != 10)
		return 2;
	var values:Array<Int32> = [1, 2, 3], numbers:Array<Float> = [for (value in values) value * ratio];
	if (numbers[2] != 0.75)
		return 3;
	var boxed:Dynamic = wide;
	if (!(boxed is Int) || boxed != 8)
		return 4;
	var sample = new Sample();
	if (sample.count + 1 != 4 || sample.weight * 2 != 1.0 || sizeof<Sample>() != 16)
		return 5;
	return 42;
}
