// expect-exit: 42
// Casting Dynamic / Array<Dynamic> to concrete typed arrays (including through
// erased generic classes whose methods are inlined with closures, repeated casts
// of a forwarded Array<Dynamic> alias, value-class arrays, null, and rejection).

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

struct Pair {
	public final a:Int;
	public final b:Int;
}

class Holder<T> {
	var cached:Null<Array<T>> = null;

	public function new() {}

	public function collect(count:Int, make:(Int) -> T):Array<T> {
		if (cached != null)
			return cached;
		var out:Array<T> = [for (i in 0...count) make(i)];
		cached = out;
		return out;
	}
}

class Main {
	static function expectThrow(fn:() -> Void, failCode:Int):Void {
		var threw = false;
		try {
			fn();
		} catch (_:Exception) {
			threw = true;
		}
		if (!threw)
			exit(failCode);
	}

	static function main() {
		// 1. Direct Dynamic holding Array<Dynamic> cast to Array<Int>, repeated on the forwarded alias.
		var rawInts:Array<Dynamic> = [10, 20, 30];
		var dynInts:Dynamic = rawInts;
		var ints1:Array<Int> = cast dynInts;
		var ints2:Array<Int> = cast dynInts;
		if (ints1.length != 3 || ints1[0] != 10 || ints2[2] != 30)
			exit(1);
		ints1[1] = 25;
		if (ints2[1] != 25 || rawInts[1] != 25)
			exit(2);

		// 2. Float, Bool, and String typed arrays, including repeated casts.
		var rawFloats:Array<Dynamic> = [1.5, 2.5];
		var dynFloats:Dynamic = rawFloats;
		var floats1:Array<Float> = cast dynFloats;
		var floats2:Array<Float> = cast dynFloats;
		if (floats1[0] != 1.5 || floats2[1] != 2.5)
			exit(3);

		var rawBools:Array<Dynamic> = [true, false, true];
		var dynBools:Dynamic = rawBools;
		var bools1:Array<Bool> = cast dynBools;
		var bools2:Array<Bool> = cast dynBools;
		if (!bools1[0] || bools1[1] || !bools2[2])
			exit(4);

		var rawStrings:Array<Dynamic> = ["alpha", "beta"];
		var dynStrings:Dynamic = rawStrings;
		var strings1:Array<String> = cast dynStrings;
		var strings2:Array<String> = cast dynStrings;
		if (strings1[0] != "alpha" || strings2[1] != "beta")
			exit(5);

		// 3. Erased generic class returning Array<T> with closure argument (inlined in release).
		var intHolder = new Holder<Int>();
		var hi1 = intHolder.collect(3, i -> i + 4);
		var hi2 = intHolder.collect(3, i -> i + 100);
		if (hi1.length != 3 || hi1[0] != 4 || hi2[2] != 6)
			exit(6);

		var floatHolder = new Holder<Float>();
		var hf1 = floatHolder.collect(2, i -> i * 0.5 + 1.0);
		var hf2 = floatHolder.collect(2, _ -> 0.0);
		if (hf1[0] != 1.0 || hf2[1] != 1.5)
			exit(7);

		var boolHolder = new Holder<Bool>();
		var hb1 = boolHolder.collect(2, i -> i == 0);
		var hb2 = boolHolder.collect(2, _ -> false);
		if (!hb1[0] || hb2[1])
			exit(8);

		var pairHolder = new Holder<Pair>();
		var hp1 = pairHolder.collect(2, i -> new Pair(i + 1, i + 10));
		var hp2 = pairHolder.collect(2, _ -> new Pair(0, 0));
		if (hp1[0].a != 1 || hp2[1].b != 11)
			exit(9);

		// 4. Value-class array cast directly from Array<Dynamic> via Dynamic (and repeated).
		var rawPairs:Array<Dynamic> = [new Pair(2, 3), new Pair(4, 5)];
		var dynPairs:Dynamic = rawPairs;
		var pairs1:Array<Pair> = cast dynPairs;
		var pairs2:Array<Pair> = cast dynPairs;
		if (pairs1[0].a != 2 || pairs2[1].b != 5)
			exit(10);

		// 5. Null passes through cleanly.
		var nullDyn:Dynamic = null;
		var nullInts:Null<Array<Int>> = cast nullDyn;
		if (nullInts != null)
			exit(11);

		// 6. Invalid casts still throw cleanly.
		var notArray:Dynamic = "hello";
		expectThrow(() -> {
			var bad:Array<Int> = cast notArray;
			if (bad.length == 0)
				exit(12);
		}, 13);

		var badElements:Array<Dynamic> = [1, "oops"];
		var dynBad:Dynamic = badElements;
		expectThrow(() -> {
			var bad:Array<Int> = cast dynBad;
			if (bad.length == 0)
				exit(14);
		}, 15);

		// Already-retyped Array<String> and forwarded Array<Int> reject incompatible targets.
		expectThrow(() -> {
			var wrong:Array<Int> = cast dynStrings;
			if (wrong.length == 0)
				exit(16);
		}, 17);

		expectThrow(() -> {
			var wrong:Array<Float> = cast dynInts;
			if (wrong.length == 0)
				exit(18);
		}, 19);

		exit(42);
	}
}
