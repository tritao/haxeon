// A function returning a nullable scalar that its callers call directly returns a flag and a payload (ADR 0023): results
// tested in a local allocate nothing (counted here on HashLink, by Wasm parity's census on Wasm), and results that reach a
// box, a virtual call, a closure or a container keep their values.
#if hl
import std.memory.Collector;
#end

function half(index:Int):Null<Float>
	return index % 3 == 0 ? null : index * 0.5;

function parity(index:Int):Null<Bool>
	return index % 3 == 0 ? null : index % 2 == 0;

function wide(index:Int):Null<Int64>
	return index % 3 == 0 ? null : (index:Int64);

function same(value:Null<Int>):Null<Int>
	return value;

function countDown(value:Int):Null<Int>
	return value <= 0 ? null : value == 1 ? 1 : countDown(value - 1);

class Shape {
	public function new() {}

	public function area():Null<Float>
		return null;
}

class Square extends Shape {
	final side:Float;

	public function new(side:Float) {
		super();
		this.side = side;
	}

	override public function area():Null<Float>
		return side * side;
}

class Counter {
	var next = 0;

	public function new() {}

	public function take():Null<Int>
		return next >= 3 ? null : next++;
}

function main():Int {
	if (half(3) != null || half(4) != 2.0 || parity(2) != true || parity(3) != null || wide(5) != (5:Int64))
		return 1;
	if (same(null) != null || same(7) != 7 || countDown(4) != 1 || countDown(0) != null)
		return 2;

	var boxed:Dynamic = half(5);
	var list:Array<Null<Float>> = [half(3), half(2)];
	if (boxed != 2.5 || list[0] != null || list[1] != 1.0)
		return 3;

	var shapes:Array<Shape> = [new Shape(), new Square(3.0)];
	if (shapes[0].area() != null || shapes[1].area() != 9.0)
		return 4;
	var call:Int->Null<Float> = half;
	if (call(3) != null || call(8) != 4.0)
		return 5;

	var counter = new Counter(), total = 0;
	while (true) {
		var value = counter.take();
		if (value == null)
			break;
		total += value;
	}
	if (total != 3)
		return 6;

	#if hl
	var before = Collector.allocations();
	#end
	var sum = 0.0, even = 0, last:Int64 = 0;
	for (index in 0...1000) {
		var value = half(index);
		if (value != null)
			sum += value;
		if (parity(index) == true)
			even++;
		var large = wide(index);
		if (large != null)
			last = large;
	}
	#if hl
	if (Collector.allocations() != before)
		return 7;
	#end
	if (sum != 166333.5 || even != 333 || last != (998:Int64))
		return 8;
	return 42;
}

/** The calls of `main`'s loop, which Wasm parity runs `n` times and counts the allocations of. */
class NullableResultCensus {
	public static function perform(n:Int):Int {
		var found = 0;
		for (index in 0...n) {
			if (half(index) != null)
				found++;
			if (parity(index) == true)
				found++;
			if (wide(index) != null)
				found++;
		}
		return found;
	}
}
