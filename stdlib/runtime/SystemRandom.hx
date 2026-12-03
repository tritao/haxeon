package runtime;

/*
 * The runtime's own random generator, which `std.random.Random.fromEntropy` mixes into its seed and the compatibility
 * package's `Std.random` draws from.
 */

#if !wasm
/**
 * A pseudo-random `Int` from 0 to `limit - 1`, or 0 when `limit` is not positive; not for cryptography. HashLink seeds
 * its generator from the time and the process id.
 */
@:hlNative("haxeon_runtime", "__std_random")
extern function next(limit:Int):Int;
#else
/**
 * A pseudo-random `Int` from 0 to `limit - 1`, or 0 when `limit` is not positive; not for cryptography.
 * Wasm draws from a xorshift32 generator with a fixed seed, so every session sees the same sequence. HashLink seeds its
 * generator from the time and the process id, as Haxe does; seeding here needs a host clock that every Wasm compile has,
 * and HaxeonHost is only registered for full Wasm builds. It is not suitable for anything secret.
 */
function next(limit:Int):Int {
	if (limit <= 0)
		return 0;
	var state = RandomState.state;
	state ^= state << 13;
	state ^= state >>> 17;
	state ^= state << 5;
	RandomState.state = state;
	// Drop the sign bit so the remainder is never negative.
	return (state >>> 1) % limit;
}

private class RandomState {
	public static var state = 0x2545F491;
}
#end
