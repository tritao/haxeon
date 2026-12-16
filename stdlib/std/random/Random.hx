package std.random;

/**
 * A pseudo-random generator, seeded: the same seed gives the same values on every target, for reproducible tests,
 * simulations and procedural content. It is xoshiro128** (Blackman and Vigna), its state filled from the seed by
 * splitmix32. It is not for cryptography: its values can be predicted from a few of them.
 */
class Random {
	var s0:Int;
	var s1:Int;
	var s2:Int;
	var s3:Int;

	/** A generator whose values follow from `seed` alone. */
	public function new(seed:Int) {
		var state = seed;
		inline function next():Int {
			state += 0x9E3779B9;
			var z = state;
			z = (z ^ (z >>> 16)) * 0x85EBCA6B;
			z = (z ^ (z >>> 13)) * 0xC2B2AE35;
			return z ^ (z >>> 16);
		}
		s0 = next();
		s1 = next();
		s2 = next();
		s3 = next();
	}

	/** A generator seeded from the clocks and the runtime's own generator: different on each call and each run. */
	public static function fromEntropy():Random {
		var microseconds = std.time.Clock.unixTime() * 1000000.0, cpu = std.time.Clock.processCpuTime() * 1000000000.0;
		return new Random((microseconds % 2147483647.0).toInt() ^ (cpu % 2147483647.0).toInt()
			^ runtime.SystemRandom.next(0x7FFFFFFF));
	}

	/** The next 32 random bits, as an `Int`. */
	public function nextInt():Int {
		var result = rotate(s1 * 5, 7) * 9, t = s1 << 9;
		s2 ^= s0;
		s3 ^= s1;
		s1 ^= s2;
		s0 ^= s3;
		s2 ^= t;
		s3 = rotate(s3, 11);
		return result;
	}

	/** A `Float` from 0 to 1, 1 excluded, with 53 random bits. */
	public function float():Float {
		var high = nextInt() >>> 5, low = nextInt() >>> 6;
		return (high * 67108864.0 + low) / 9007199254740992.0;
	}

	/** An `Int` from 0 to `limit - 1`; `limit` must be positive. */
	public function int(limit:Int):Int {
		if (limit <= 0)
			throw new Exception('the limit $limit is not positive');
		return (float() * limit).toInt();
	}

	/** An `Int` from `min` to `max`, both included; `min` must not be more than `max`. */
	public function range(min:Int, max:Int):Int {
		if (min > max)
			throw new Exception('the minimum $min is more than the maximum $max');
		var span:Float = (max:Float) - (min:Float) + 1.0;
		return ((min:Float) + (float() * span).floor()).toInt();
	}

	/** `true` or `false`, each half the time. */
	public function bool():Bool
		return nextInt() < 0;

	/** One of `values`, each as likely; `values` must not be empty. */
	public function pick<T>(values:Array<T>):T {
		if (values.length == 0)
			throw new Exception("there are no values to pick from");
		return values[int(values.length)];
	}

	/** Puts `values` in a random order, in place, each order as likely (Fisher-Yates). */
	public function shuffle<T>(values:Array<T>):Void {
		var index = values.length;
		while (index > 1) {
			var other = int(index--);
			var held = values[index];
			values[index] = values[other];
			values[other] = held;
		}
	}

	static inline function rotate(value:Int, count:Int):Int
		return (value << count) | (value >>> (32 - count));
}
