package compiler.core;

import haxe.crypto.Sha256;
import haxe.io.Bytes;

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
		return Sha256.make(Bytes.ofString(text)).toHex();
}
