package compiler.core;

import std.bytes.Bytes;
import std.crypto.Sha256;
import std.text.StringBuilder;

/**
 * The lowercase hex SHA-256 of a string's UTF-8 bytes. Stock Haxe's `Sha256.encode` pads a non-ASCII string by its UTF-16
 * length, so its digest is not the SHA-256 and differs from Haxeon's; hashing the bytes gives one name in both builds.
 */
class TextDigest {
	/**
	 * What follows a compiler program's name in that of the file beside it with the identity all programs built from the same sources
	 * share (`build.CompilerSources.identity`, `compiler.modules.CodeIdentityTable.compilerVersion`).
	 */
	public static inline final PROGRAM_IDENTITY_SUFFIX = ".identity";

	public static function sha256(text:String):String
		return Sha256.digest(Bytes.ofString(text)).toHex();

	static inline final COMPACT_DIGITS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

	/** The length of a `compact` digest. */
	public static inline final COMPACT_LENGTH = 16;

	/**
	 * A short digest of a string for a generated name: 16 letters and digits, 95 bits of its SHA-256. It has no other character, as
	 * the C backend writes each of those as `_` (`CModule.identifier`), which would make different names one.
	 */
	public static function compact(text:String):String {
		var digest = Sha256.digest(Bytes.ofString(text)), buffer = new StringBuilder();
		for (index in 0...COMPACT_LENGTH) {
			// A byte alone would favour the first eight digits; two leave a bias below one part in a thousand.
			var value = (digest.get(index * 2) << 8) | digest.get(index * 2 + 1);
			buffer.appendChar(COMPACT_DIGITS.utf8Bytes().get(value % COMPACT_DIGITS.byteLength()));
		}
		return buffer.toString();
	}
}
