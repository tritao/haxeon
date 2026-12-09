package std.random;

#if wasm
#error "std.random.SecureRandom is not available on Wasm yet: it reads the operating system's secure source"
#end
import std.bytes.Bytes;

@:hlNative("haxeon_runtime", "__random_secure_bytes")
internal extern function nativeFill(out:Bytes):Void;

/**
 * Bytes from the operating system's secure source (`/dev/urandom`, `BCryptGenRandom`): unpredictable, for keys, tokens
 * and anything an attacker must not guess. `Random` is the seeded generator for everything else.
 */
class SecureRandom {
	/** `count` secure random bytes. Throws when the system's source cannot be read, which does not happen on a working system. */
	public static function bytes(count:Int):Bytes {
		var result = Bytes.alloc(count);
		nativeFill(result);
		return result;
	}
}
