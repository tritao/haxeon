package std.random;

import std.bytes.Bytes;
#if wasm
import std.RuntimeError;
import std.RuntimeErrorKind;
#end

#if !wasm
@:hlNative("haxeon_runtime", "__random_secure_bytes")
internal extern function nativeFill(out:Bytes):Void;
#end

/**
 * Bytes from the host's cryptographically secure source (`/dev/urandom`, `BCryptGenRandom`, Web Crypto
 * `crypto.getRandomValues`): unpredictable, for keys, tokens and anything an attacker must not guess.
 * `Random` is the seeded generator for everything else.
 */
class SecureRandom {
	/** `count` secure random bytes. Throws when the system's source cannot be read, which does not happen on a working system. */
	public static function bytes(count:Int):Bytes {
		var result = Bytes.alloc(count);
		#if wasm
		if (count > 0 && runtime.wasm.HaxeonHost.randomBytes(result) == 0)
			throw new RuntimeError(RuntimeErrorKind.InvalidState,
				"host CSPRNG (haxeon_host_random_bytes) failed");
		#else
		nativeFill(result);
		#end
		return result;
	}
}
