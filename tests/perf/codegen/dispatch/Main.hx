#if !wasm
import std.memory.Collector;
import std.process.Environment;
import std.time.Instant;
#end

enum Expr {
	Lit(value:Int);
	Add(left:Expr, right:Expr);
	Sub(left:Expr, right:Expr);
	Mul(left:Expr, right:Expr);
	Neg(inner:Expr);
}

interface Scorer {
	function score(x:Int):Int;
}

class LinearScorer implements Scorer {
	final slope:Int;
	final bias:Int;

	public function new(slope:Int, bias:Int) {
		this.slope = slope;
		this.bias = bias;
	}

	public function score(x:Int):Int
		return x * slope + bias;
}

class QuadScorer implements Scorer {
	final scale:Int;

	public function new(scale:Int) {
		this.scale = scale;
	}

	public function score(x:Int):Int
		return ((x & 255) * (x & 255)) * scale;
}

class BitScorer implements Scorer {
	final mask:Int;

	public function new(mask:Int) {
		this.mask = mask;
	}

	public function score(x:Int):Int
		return (x ^ mask) + (x & 63);
}

class ClampScorer implements Scorer {
	final limit:Int;

	public function new(limit:Int) {
		this.limit = limit;
	}

	public function score(x:Int):Int {
		var v = x & 1023;
		return v > limit ? limit : v;
	}
}

typedef StatRecord = {
	var sum:Int;
	var count:Int;
	var weight:Int;
}

class Main {
	static function buildExpr(depth:Int, seed:Int):Expr {
		if (depth <= 0)
			return Lit((seed & 15) + 1);
		var left = buildExpr(depth - 1, seed * 3 + 1), right = buildExpr(depth - 1, seed * 5 + 2);
		return switch (depth + seed) & 3 {
			case 0: Add(left, right);
			case 1: Sub(left, right);
			case 2: Mul(left, Lit((seed & 3) + 1));
			default: Neg(Add(left, right));
		};
	}

	static function evalExpr(expr:Expr):Int
		return switch expr {
			case Lit(v): v;
			case Add(a, b): evalExpr(a) + evalExpr(b);
			case Sub(a, b): evalExpr(a) - evalExpr(b);
			case Mul(a, b): evalExpr(a) * evalExpr(b);
			case Neg(inner): -evalExpr(inner);
		};

	static function accumulate(rec:StatRecord, delta:Int):Void {
		rec.sum += delta * rec.weight;
		rec.count += 1;
	}

	@:noInline static function runWorkload(scale:Int):Int {
		var total = 0;
		// 1. Closed-enum ADT construction & recursive pattern matching
		var exprs = [for (i in 0...64) buildExpr(7, i + 1)];
		for (_ in 0...(600 * scale))
			for (expr in exprs)
				total += evalExpr(expr);

		// 2. Polymorphic interface dispatch across 4 concrete implementors
		var scorers:Array<Scorer> = [for (i in 0...64) switch i & 3 {
			case 0: new LinearScorer(3, i);
			case 1: new QuadScorer(2);
			case 2: new BitScorer(0x55aa);
			default: new ClampScorer(400 + i);
		}];
		var iters = 1000000 * scale;
		for (i in 0...iters)
			total += scorers[i & 63].score(i);

		// 3. Typed structural record reads and writes
		var records:Array<StatRecord> = [for (i in 0...32) {sum: 0, count: 0, weight: (i & 7) + 1}];
		for (i in 0...iters)
			accumulate(records[i & 31], i & 15);
		for (rec in records)
			total += rec.sum + rec.count;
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
		println('BENCH dispatch checksum=$checksum allocs=$allocs alloc_bytes=$allocBytes median_ms=$medianMs');
	}
	#end
}
