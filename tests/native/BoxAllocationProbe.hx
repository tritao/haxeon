import std.process.Environment;

@:hlNative("jitbox") private extern class BoxHooks {
	static function supported():Bool;
	static function mode(value:Int):Void;
	static function eligibility():Bool;
	static function count():Int;
	static function major():Void;
	static function padding(value:Dynamic):Bool;
	static function value(value:Dynamic):Int;
}

class BoxAllocationProbe {
	static final keep:Array<Dynamic> = [for (_ in 0...128) null];

	/**
	 * Boxed values start here, above the small Ints the runtime boxes once and shares (HL_STATIC_INT_MIN until
	 * HL_STATIC_INT_COUNT later), so every box below is a new allocation: what this probe measures and dirties.
	 */
	static inline final BASE = 100000;

	@:noInline static function boxed(value:Int):Dynamic {
		return value;
	}

	static function allocate(n:Int):Bool {
		for (i in 0...n) {
			var v = boxed(BASE + i);
			var actual = BoxHooks.value(v);
			if (actual != BASE + i || !BoxHooks.padding(v))
				return false;
			keep[i & 127] = v;
		}
		return true;
	}

	static function fail(code:Int):Void {
		BoxHooks.mode(0);
		Environment.exit(code);
	}

	static function main():Void {
		// Exit status 77 tells the script this target has no inline allocation to test.
		if (!BoxHooks.supported())
			Environment.exit(77);
		if (!BoxHooks.eligibility())
			fail(8);
		if (!allocate(1000))
			fail(1);
		BoxHooks.major();
		for (mode in 1...4) {
			if (!allocate(17))
				fail(2);
			BoxHooks.mode(mode);
			if (!allocate(1000))
				fail(3);
			var count = BoxHooks.count();
			if (mode != 2 && count < 1000)
				fail(4);
			BoxHooks.mode(0);
		}
		// Between samples compiled code may box inline, and must count what it boxes there.
		BoxHooks.mode(4);
		if (!allocate(70000))
			fail(9);
		var sampled = BoxHooks.count();
		if (sampled < 9990 || sampled > 10010)
			fail(10);
		BoxHooks.mode(0);
		if (!allocate(100000))
			fail(5);
		var a = 1.0, b = 2.0, c = 3.0, d = 4.0, e = 5.0, f = 6.0;
		var live = boxed(42);
		for (i in 0...100000) {
			var sentinel = a + 0.25;
			var v:Dynamic = BASE + i;
			a = sentinel + 0.75;
			b += 2;
			c += 3;
			d += 4;
			e += 5;
			f += 6;
			var actual = BoxHooks.value(v);
			if (actual != BASE + i || !BoxHooks.padding(v))
				fail(6);
			keep[i & 127] = v;
		}
		BoxHooks.major();
		if (a + b + c + d + e + f != 2100021.0 || BoxHooks.value(live) != 42)
			fail(7);
		println("PASS: integer box defaults, dirty padding, live values and runtime hooks");
	}
}
