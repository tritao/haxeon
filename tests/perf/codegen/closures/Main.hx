#if !wasm
import std.memory.Collector;
import std.process.Environment;
import std.time.Instant;
#end

class Accumulator {
	public var factor:Int;
	public var offset:Int;

	public function new(factor:Int, offset:Int) {
		this.factor = factor;
		this.offset = offset;
	}

	public function apply(x:Int):Int
		return x * factor + offset;
}

class Main {
	static function foldInt(items:Array<Int>, init:Int, fn:(Int, Int) -> Int):Int {
		var acc = init;
		for (item in items)
			acc = fn(acc, item);
		return acc;
	}

	static function mapInt(items:Array<Int>, fn:Int->Int):Array<Int> {
		var out:Array<Int> = [];
		for (item in items)
			out.push(fn(item));
		return out;
	}

	static function countMatching(items:Array<Int>, pred:Int->Bool):Int {
		var count = 0;
		for (item in items)
			if (pred(item))
				count++;
		return count;
	}

	static function makeLinear(slope:Int, bias:Int):Int->Int
		return (x:Int) -> x * slope + bias;

	@:noInline static function runWorkload(scale:Int):Int {
		var base = [for (i in 0...1024)(i * 17 + 3) & 255];
		var total = 0;

		// 1. Non-escaping and capturing higher-order pipelines
		var rounds = 400 * scale;
		for (round in 0...rounds) {
			var shift = (round & 7) + 1;
			var bias = round & 31;
			var mapped = mapInt(base, x -> (x + bias) * shift);
			var threshold = 400 + (round & 63);
			total += countMatching(mapped, x -> x > threshold);
			var running = 0;
			total += foldInt(mapped, round, (acc, x) -> {
				running += x & 3;
				acc + (x ^ running);
			});
		}

		// 2. Escaping capturing closures + instance method closures in a dispatch table
		var accA = new Accumulator(3, 5), accB = new Accumulator(7, -2);
		var ops:Array<Int->Int> = [
			makeLinear(2, 1),
			makeLinear(5, -3),
			accA.apply,
			accB.apply,
			(x:Int) -> (x << 1) ^ (x >> 1)
		];
		var calls = 1500000 * scale;
		for (i in 0...calls)
			total += ops[i % ops.length](i & 1023);

		return total;
	}

	#if wasm
	public static function main():Int
		return runWorkload(1);
	#else
	static function medianOf(values:Array<Float>):Float {
		for (i in 1...values.length) {
			var v = values[i], j = i - 1;
			while (j >= 0 && values[j] > v) {
				values[j + 1] = values[j];
				j--;
			}
			values[j + 1] = v;
		}
		return values[values.length >> 1];
	}

	public static function main():Void {
		var args = Environment.arguments(), scale = args.length > 0 && args[0] == "2" ? 2 : 1;
		var allocsBefore = Collector.allocations(),
			bytesBefore = Collector.allocatedBytes(),
			checksum = runWorkload(scale),
			allocs = Collector.allocations() - allocsBefore,
			allocBytes = Collector.allocatedBytes() - bytesBefore;
		var times:Array<Float> = [];
		for (_ in 0...5) {
			var t0 = Instant.now(), check = runWorkload(scale), elapsed = t0.elapsed() * 1000.0;
			if (check != checksum)
				throw 'checksum mismatch: $check != $checksum';
			times.push(elapsed);
		}
		var medianMs = Math.round(medianOf(times) * 100.0) / 100.0;
		println('BENCH closures checksum=$checksum allocs=$allocs alloc_bytes=$allocBytes median_ms=$medianMs');
	}
	#end
}
