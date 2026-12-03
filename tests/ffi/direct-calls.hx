import DirectCalls;
import MissingCalls;
import haxe.Int64;
import std.memory.Collector;

/**
 * Every scalar shape of a direct C call (tests/integration/test-direct-c-calls.sh): its values, narrow integers and `bool32`
 * converted to their C types both ways, and that a call allocates nothing. A Bytes object passes as its data: a record read,
 * a null record, a record written in place, and a span with its length.
 */
class DirectCallsCheck {
	static inline final CALLS = 1000;

	static var failures = 0;

	static function check(shape:String, ok:Bool, allocated:Int64):Void {
		Sys.println('$shape ${ok ? "ok" : "WRONG"} allocated=$allocated');
		if (!ok || allocated != 0)
			failures++;
	}

	public static function run():Int {
		var before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			DirectCalls.touch();
		check("void", true, Collector.allocatedBytes() - before);

		var ok = DirectCalls.i8(-128) == 127 && DirectCalls.i8(5) == 4 && DirectCalls.i8Noisy() == 127;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.i8(1) == 0;
		check("i8", ok, Collector.allocatedBytes() - before);

		ok = DirectCalls.u8(255) == 0 && DirectCalls.u8(300) == 45;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.u8(1) == 2;
		check("u8", ok, Collector.allocatedBytes() - before);

		ok = DirectCalls.i16(-32768) == 32767;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.i16(-5) == -6;
		check("i16", ok, Collector.allocatedBytes() - before);

		ok = DirectCalls.u16(65535) == 0 && DirectCalls.u16Noisy() == 65535;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.u16(7) == 8;
		check("u16", ok, Collector.allocatedBytes() - before);

		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.widen(255, 300, 70000, -1) == -449825;
		check("narrow-arguments", ok, Collector.allocatedBytes() - before);

		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.i32(10, 52) == -42;
		check("i32", ok, Collector.allocatedBytes() - before);

		ok = DirectCalls.u32(0x80000000) == 0;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.u32(0x40000001) == 0x80000002;
		check("u32", ok, Collector.allocatedBytes() - before);

		var large = Int64.make(1, 0), tripled = Int64.make(3, 0);
		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.i64(large) == tripled;
		check("i64", ok, Collector.allocatedBytes() - before);

		var all = Int64.make(-1, -1), zero = Int64.make(0, 0);
		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.u64(all) == zero;
		check("u64", ok, Collector.allocatedBytes() - before);

		// 0.1 is rounded to single precision on the way in.
		ok = Math.abs(DirectCalls.f32(0.1) - 0.05000000074505806) < 1e-12;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.f32(3.0) == 1.5;
		check("f32", ok, Collector.allocatedBytes() - before);

		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.f64(84.0, 2.0) == 42.0;
		check("f64", ok, Collector.allocatedBytes() - before);

		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && !DirectCalls.bool(true) && DirectCalls.bool(false);
		check("bool32", ok, Collector.allocatedBytes() - before);

		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok
				&& DirectCalls.mixed(1, 2.0, Int64.ofInt(3), 4.0, 5, 6.0, 7, 8.0, 9, 10.0, 11, 12.0, 13, 14.0, 15, 16.0)
				== 136.0;
		check("mixed", ok, Collector.allocatedBytes() - before);

		// A function value of a C function is a closure of its address, as an address that arrives at run time becomes.
		var integers = DirectCalls.spillIntegers, floats = DirectCalls.spillFloats, one = Int64.ofInt(1);
		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && integers(1, 2, 3, 4, 5, 6, 7, 8, 9, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 8.0) == 310.0
				&& floats(one, one, one, one, one, one, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 2.0) == 71.0;
		check("indirect", ok, Collector.allocatedBytes() - before);

		var pair = new direct_pair();
		pair.left = 7;
		pair.right = 3;
		ok = DirectCalls.pairDifference(null) == -1;
		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.pairDifference(pair) == 4;
		check("record", ok, Collector.allocatedBytes() - before);

		before = Collector.allocatedBytes();
		for (_ in 0...CALLS)
			DirectCalls.pairSwap(pair);
		check("record in place", pair.left == 7 && pair.right == 3, Collector.allocatedBytes() - before);
		DirectCalls.pairSwap(pair);
		check("record written", pair.left == 3 && pair.right == 7, 0);

		var span = std.bytes.Bytes.alloc(300);
		for (index in 0...span.length)
			span.set(index, index & 0xff);
		before = Collector.allocatedBytes();
		ok = true;
		for (_ in 0...CALLS)
			ok = ok && DirectCalls.spanSum(span) == 33586;
		check("span", ok, Collector.allocatedBytes() - before);

		// A plain call runs in the GC's blocking mode, as C code may wait on a thread that needs a collection; a @nonBlocking one's does not.
		check("blocking mode", DirectCalls.blocking() == 1 && DirectCalls.nonBlockingCall() == 0, 0);

		// A library that is not there fails the first call to it, not the program's start.
		var missing = try {
			MissingCalls.absent(1);
			"";
		} catch (error:Dynamic) Std.string(error);
		check("missing library", missing.indexOf("direct_call_missing") >= 0, 0);
		return failures;
	}
}

function main():Int
	return DirectCallsCheck.run() == 0 ? 42 : 1;
