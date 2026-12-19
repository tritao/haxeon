package haxe.crypto;

import haxe.io.Bytes;

/** Haxe's SHA-256 API, over `std.crypto.Sha256`. */
class Sha256 {
	/** The SHA-256 digest of `text`'s UTF-8 bytes, in lowercase hexadecimal. */
	public static function encode(text:String):String
		return std.crypto.Sha256.digest(Bytes.ofString(text)).toHex();

	/** The SHA-256 digest of `input`: 32 bytes. */
	public static function make(input:Bytes):Bytes
		return std.crypto.Sha256.digest(input);

	/** The digest computed in Haxe, for parity tests. */
	public static function portableMake(input:Bytes):Bytes
		return std.crypto.Sha256.portableDigest(input);
}
