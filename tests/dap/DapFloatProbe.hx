// Float locals the compiled code keeps in registers while the DAP test calls functions by evaluation, which use the same
// registers: what the program goes on to compute from them is as it was. A function makes no call between its locals and their
// use, as a call would have them on the stack.
class DapFloatProbe {
	static function clobber(seed:Float):Float {
		var a = seed + 101,
			b = seed + 102,
			c = seed + 103,
			d = seed + 104,
			e = seed + 105,
			f = seed + 106,
			g = seed + 107,
			h = seed + 108,
			i = seed + 109,
			j = seed + 110,
			k = seed + 111,
			l = seed + 112,
			m = seed + 113,
			n = seed + 114,
			o = seed + 115,
			p = seed + 116;
		return a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p;
	}

	// Leaves the float registers as `clobber` had them, and never returns.
	static function fail(seed:Float):Float {
		var total = clobber(seed);
		if (total > 0)
			throw "clobbered";
		return total;
	}

	static function work(seed:Float):Float {
		var a = seed + 1,
			b = seed + 2,
			c = seed + 3,
			d = seed + 4,
			e = seed + 5,
			f = seed + 6,
			g = seed + 7,
			h = seed + 8,
			i = seed + 9,
			j = seed + 10,
			k = seed + 11,
			l = seed + 12,
			m = seed + 13,
			n = seed + 14,
			o = seed + 15,
			p = seed + 16;
		var none = 0.0; // @stop
		return none + a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p;
	}

	// As `work`, with Float32 locals, which a float register holds in its low 32 bits.
	static function singles(seed:Float32):Float32 {
		var a:Float32 = seed + 1,
			b:Float32 = seed + 2,
			c:Float32 = seed + 3,
			d:Float32 = seed + 4,
			e:Float32 = seed + 5,
			f:Float32 = seed + 6,
			g:Float32 = seed + 7,
			h:Float32 = seed + 8,
			i:Float32 = seed + 9,
			j:Float32 = seed + 10,
			k:Float32 = seed + 11,
			l:Float32 = seed + 12,
			m:Float32 = seed + 13,
			n:Float32 = seed + 14,
			o:Float32 = seed + 15,
			p:Float32 = seed + 16;
		var none:Float32 = 0.0; // @singles
		return none + a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p;
	}

	static function main() {
		println("returned " + work(0.5));
		println("threw " + work(1.5));
		if (work(0) < 0)
			println(fail(0));
		println("singles " + singles(0.25));
	}
}
