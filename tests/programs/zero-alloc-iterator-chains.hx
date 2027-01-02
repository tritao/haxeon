#if !wasm
import std.memory.Collector;
#end

/**
 * Allocation-free iterator chains over arrays, flat struct arrays, integer ranges, and generic numeric code.
 * Every hot path is declared `@:noGc` and measured for zero heap allocations on HashLink, AOT C, Wasm32, and Wasm GC
 * (`ZeroAllocIteratorChainsMain` runs `Census` across all targets with inlining both off and on).
 */
struct Point implements Equatable {
	public var x:Float;
	public var y:Float;
	public var tag:Int;
}

@:noGc function isEven(value:Int):Bool
	return value % 2 == 0;

@:noGc function doubleInt(value:Int):Int
	return value * 2;

/** Chained filter + map + fold over `Array<Int>`, capturing local bounds and mutating a local counter. */
@:noGc function intArrayChain(values:Array<Int>, minValue:Int, scale:Int):Int {
	var seen = 0;
	var folded = values.iterator()
		.filter(x -> {
			seen++;
			return x > minValue;
		})
			.map(x -> x * scale)
			.fold(10, (acc, v) -> acc + v);
	return folded + seen;
}

/** Chained filter + map + sum over a flat struct array `Array<Point>` with captured local threshold. */
@:noGc function structArraySum(points:Array<Point>, minX:Float):Float {
	return points.iterator()
		.filter(p -> p.x > minX)
		.map(p -> p.x + p.y)
		.sum();
}

/** Multi-statement and early-return lambdas over `Array<Point>`, plus `find` returning unboxed `Null<Point>`. */
@:noGc function structArrayFindAndFold(points:Array<Point>, minTag:Int):Float {
	var best = points.iterator()
		.filter(p -> {
			if (p.tag < minTag)
				return false;
			if (p.x < 0.0)
				return false;
			return p.y > 0.0;
		})
			.find(p -> p.tag == minTag + 1);
	var base = best == null ? 0.0 : best.x * 10.0 + best.y;
	var idx = points.findIndex(p -> p.tag == minTag + 2);
	var weighted = points.iterator()
		.skip(1)
		.filter(p -> p.tag >= minTag)
		.map(p -> {
			var dx = p.x + 1.0;
			var dy = p.y * 2.0;
			return dx + dy;
		})
			.take(3)
			.fold(0.0, (acc, v) -> acc + v);
	return base + idx + weighted;
}

/** Range pipelines (`a...b`) with filter, map, take, skip, takeWhile, skipWhile, count, any, all, sum. */
@:noGc function rangeChains(n:Int):Int {
	var sqCount = (0...n)
		.filter(i -> i % 2 == 0)
		.map(i -> i * i)
		.count(v -> v > 100);
	var hasFortyTwo = (0...n)
		.filter(i -> i % 3 == 0)
		.any(i -> i == 42);
	var allPositive = (1...n)
		.filter(isEven)
		.map(doubleInt)
		.all(v -> v > 0);
	var sliced = (0...n)
		.skip(5)
		.filter(i -> i % 2 == 1)
		.take(4)
		.sum();
	var bounded = (0...n)
		.skipWhile(i -> i < 10)
		.takeWhile(i -> i < 15)
		.sum();
	var filteredCount = (0...n)
		.filter(i -> i % 5 == 0)
		.count();
	// `take(0)` must pull zero elements and never invoke upstream lambdas.
	var zeroVisits = 0;
	var zeroSum = (0...n)
		.map(i -> {
			zeroVisits++;
			return i;
		})
			.take(0)
			.sum();
	// `any` and `all` must short-circuit.
	var anyVisits = 0;
	var foundEarly = (0...n).any(i -> {
		anyVisits++;
		return i == 3;
	});
	var allVisits = 0;
	var failedEarly = (0...n).all(i -> {
		allVisits++;
		return i < 4;
	});
	if (!hasFortyTwo || !allPositive || zeroVisits != 0 || zeroSum != 0 || !foundEarly || anyVisits != 4
		|| failedEarly || allVisits != 5)
		return -1;
	return sqCount + sliced + bounded + filteredCount;
}

/** `for (v in chain)` over arrays, struct arrays, and ranges, including `continue` and `break`. */
@:noGc function forInChains(values:Array<Int>, points:Array<Point>, n:Int):Float {
	var total = 0.0;
	for (v in values.iterator().filter(x -> x > 0).map(x -> x * 2)) {
		if (v == 4)
			continue;
		if (v > 14)
			break;
		total += v;
	}
	for (d in points.iterator().filter(p -> p.x > 0.0).map(p -> p.x + p.y).take(4))
		total += d;
	for (k in (0...n).filter(i -> i % 2 == 0).skip(1).take(3))
		total += k;
	return total;
}

/** `forEach` mutating a local accumulator (prunes unused mutable-capture cell), direct array terminals, and nested chains. */
@:noGc function forEachAndNested(values:Array<Int>, floats:Array<Float>):Float {
	var acc = 0;
	// Variable shadowing: outer `x` must survive inner `x` parameters.
	var x = 77;
	values.iterator().filter(x -> x > 2).map(x -> x * 3).forEach(v -> acc += v);
	var directSum = values.sum() + values.count(v -> v > 3) + values.fold(0, (a, b) -> a + b);
	var floatSum = floats.sum() + floats.iterator().filter(v -> v > 1.0).sum();
	var nested = (0...6).map(r -> (0...6).filter(c -> c <= r).sum()).sum();
	var directAny = values.any(v -> v == 5) && values.all(v -> v > 0);
	var foundInt = values.find(v -> v > 5);
	if (!directAny || foundInt == null || foundInt != 6 || x != 77)
		return -1.0;
	return acc + directSum + floatSum + nested;
}

/** Generic specialization over `T:Numeric` and `Array<T>`. */
@:noGc function genericSum<T:Numeric>(items:Array<T>):T
	return items.iterator().sum();

@:noGc function genericDirectSum<T:Numeric>(items:Array<T>):T
	return items.sum();

@:noGc function emptyCases(emptyInts:Array<Int>, emptyPoints:Array<Point>):Bool {
	var nonePoint = emptyPoints.iterator().filter(p -> p.x > 0.0).find(p -> true);
	var emptyRangeSum = (5...5).filter(i -> i > 0).sum() + (5...2).map(i -> i * 2).sum();
	var emptyAny = emptyInts.iterator().any(_ -> true);
	var emptyAll = emptyInts.iterator().all(_ -> false);
	var emptyCount = emptyInts.iterator().filter(_ -> true).count();
	return nonePoint == null && emptyRangeSum == 0 && !emptyAny && emptyAll && emptyCount == 0
		&& emptyInts.sum() == 0;
}

class Census {
	static var ints:Array<Int> = [];
	static var floats:Array<Float> = [];
	static var points:Array<Point> = [];
	static var emptyInts:Array<Int> = [];
	static var emptyPoints:Array<Point> = [];

	public static function prepare():Void {
		ints = [1, 2, 3, 4, 5, 6, 7, 8];
		floats = [0.5, 1.5, 2.5, 3.5];
		points = [for (i in 0...8) Point(i * 1.5 - 1.5, i * 0.5 + 1.0, i)];
		emptyInts = [];
		emptyPoints = [];
	}

	/** 4 for each of `rounds` rounds where every `@:noGc` iterator-chain case produces its exact expected value. */
	public static function perform(rounds:Int):Int {
		var ok = 0;
		for (_ in 0...rounds) {
			if (intArrayChain(ints, 3, 2) == 10 + (4 + 5 + 6 + 7 + 8) * 2 + 8)
				ok++;
			// points with x > 0.0: i = 2..7 -> x = 1.5, 3.0, 4.5, 6.0, 7.5, 9.0; y = 2.0, 2.5, 3.0, 3.5, 4.0, 4.5
			// sum(x + y) = 3.5 + 5.5 + 7.5 + 9.5 + 11.5 + 13.5 = 51.0
			var pSum = structArraySum(points, 0.0);
			// best = points[3] (tag=3, x=3.0, y=2.5) -> base = 32.5; idx = 4;
			// skip(1) -> i=1..7, tag>=2 -> i=2,3,4 (take 3): (x+1 + 2y) = (2.5+4)+(4+5)+(5.5+6) = 6.5+9+11.5 = 27.0
			var pFind = structArrayFindAndFold(points, 2);
			if (pSum == 51.0 && pFind == 63.5)
				ok++;
			// rangeChains(50):
			// sqCount: even i in 0..49 -> i^2 > 100 -> i >= 12 -> 12,14,...,48 => 19 values
			// sliced: skip 5 -> 5..49, odd -> 5,7,9,11 (take 4) -> sum = 32
			// bounded: 10+11+12+13+14 = 60
			// filteredCount: multiples of 5 in 0..49 -> 0,5,...,45 => 10
			// total = 19 + 32 + 60 + 10 = 121
			// forInChains: values>0 *2 = 2,4,6,8,10,12,14,16 -> skip 4, break at 16 -> 2+6+8+10+12+14 = 52
			// points x>0 take 4: 3.5+5.5+7.5+9.5 = 26.0
			// range even skip 1 take 3: 2+4+6 = 12 -> total = 90.0
			if (rangeChains(50) == 121 && forInChains(ints, points, 50) == 90.0)
				ok++;
			// forEachAndNested:
			// acc = (3+4+5+6+7+8)*3 = 99
			// directSum = 36 + 5 + 36 = 77
			// floatSum = 8.0 + 7.5 = 15.5
			// nested = sum_{r=0..5} r*(r+1)/2 = 0+1+3+6+10+15 = 35 -> total = 226.5
			var gInt = genericSum(ints) + genericDirectSum(ints);
			var gFloat = genericSum(floats) + genericDirectSum(floats);
			if (forEachAndNested(ints, floats) == 226.5 && gInt == 72 && gFloat == 16.0
				&& emptyCases(emptyInts, emptyPoints))
				ok++;
		}
		return ok;
	}
}

/** `toArray()` (allocates only the final output array) and non-fused stored iterators (`take`, `skip`, `takeWhile`, `skipWhile`). */
function testAllocatingAndStored():Bool {
	var arr = (0...10).filter(i -> i % 2 == 1).map(i -> i * 10).take(3).toArray();
	if (arr.length != 3 || arr[0] != 10 || arr[1] != 30 || arr[2] != 50)
		return false;
	var storedTake = [10, 20, 30, 40].iterator().take(2);
	if (!storedTake.hasNext() || storedTake.next() != 10 || storedTake.next() != 20 || storedTake.hasNext())
		return false;
	var storedSkip = [10, 20, 30, 40].iterator().skip(2);
	if (!storedSkip.hasNext() || storedSkip.next() != 30 || storedSkip.next() != 40 || storedSkip.hasNext())
		return false;
	var storedTW = [1, 2, 5, 3].iterator().takeWhile(x -> x < 4);
	if (storedTW.toArray().join(",") != "1,2")
		return false;
	var storedSW = [1, 2, 5, 3].iterator().skipWhile(x -> x < 4);
	if (storedSW.toArray().join(",") != "5,3")
		return false;
	return true;
}

function objects():Int64
	return #if wasm 0 #else Collector.allocations() #end;

function allocated():Int64
	return #if wasm 0 #else Collector.allocatedBytes() #end;

function main():Int {
	if (!testAllocatingAndStored())
		return 10;
	Census.prepare();
	// Warm pass for any one-time initialization.
	if (Census.perform(100) != 400)
		return 1;
	var before = objects(), beforeBytes = allocated();
	var right = Census.perform(1000);
	var madeBytes = allocated() - beforeBytes, made = objects() - before;
	#if !wasm
	println('$made objects, $madeBytes bytes');
	#end
	if (right != 4000)
		return 2;
	if (made != 0 || madeBytes != 0)
		return 3;
	return 42;
}
