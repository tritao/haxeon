import std.bytes.Bytes;
import std.crypto.Sha256;
import std.time.Clock;

class Sha256Benchmark {
	static var input:Bytes = Bytes.alloc(0);

	static function main():Int {
		#if !wasm
		initialize(17000000);
		var start = Clock.unixTime();
		fast(3);
		var fastSeconds = Clock.unixTime() - start;
		start = Clock.unixTime();
		portable(3);
		println("sha256-benchmark fast=" + fastSeconds + " portable=" + (Clock.unixTime() - start));
		#end
		return 42;
	}

	@:expose public static function initialize(length:Int):Int {
		input = Bytes.alloc(length);
		for (i in 0...length)
			input.set(i, (i * 37 + 11) & 255);
		return length;
	}

	@:expose public static function fast(rounds:Int):Int {
		var result = 0;
		for (_ in 0...rounds)
			result ^= Sha256.digest(input).get(0);
		return result;
	}

	@:expose public static function portable(rounds:Int):Int {
		var result = 0;
		for (_ in 0...rounds)
			result ^= Sha256.portableDigest(input).get(0);
		return result;
	}
}
