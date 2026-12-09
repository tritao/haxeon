package portable;

import haxe.io.Bytes;

/**
 * SHA-256, whichever compiler built the program: `std.crypto.Sha256` under Haxeon, the runtime's native bound directly under
 * stock Haxe on HashLink, and Haxe's own in its interpreter.
 */
class ContentDigest {
	/** The digest of `input`: 32 bytes. */
	public static function make(input:Bytes):Bytes {
		#if haxeon
		return std.crypto.Sha256.digest(input);
		#elseif hl
		var output = Bytes.alloc(32);
		nativeDigest(input.getData(), input.length, output.getData());
		return output;
		#else
		return haxe.crypto.Sha256.make(input);
		#end
	}

	/** The digest of `input` in lowercase hexadecimal. */
	public static function makeHex(input:Bytes):String
		return make(input).toHex();

	#if (hl && !haxeon)
	@:hlNative("haxeon_runtime", "__sha256_raw")
	static function nativeDigest(input:hl.Bytes, length:Int, output:hl.Bytes):Void {}
	#end
}
